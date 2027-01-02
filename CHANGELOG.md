# Changelog

All notable changes to NexPanel. Versions follow `MAJOR.MINOR.PATCH`; the release workflow takes the notes of a
version from its section below.

## 1.6.43

### Fixed
- **Apps that did not connect** (GitHub #24, "invalid username or password" in most apps): an address typed with a
  slash at the end (`http://host/`) made apps ask for `//player_api.php`, answered with the panel's web page; slashes
  in a row are now merged like XUI's nginx, on the main server and the load balancers (API, playlists, guide,
  streams). A login sent as a `multipart/form-data` form (some apps) is now read like a normal form, as XUI's PHP does.

## 1.6.42

### Added
- **Generate trial: the reseller can type the username and password** (like XUI), or leave them empty to have them
  made for you. The group's minimum lengths apply, a taken username is refused (no trial used), and a new line's
  username / password can only use letters, digits and . _ - @ so it always works in the playback links.

### Fixed
- **A package of N months adds N calendar months** (it used to add 30 days per month): renewing 1 month gives the
  same day next month, so 31, 30, 29 or 28 days depending on the month; the last day of a month stays the last day
  (Jan 31, Feb 28, Mar 31, Apr 30). Everywhere a package sets an expiry: Renew, mass edit renew, reseller new line and
  renew, XC line API, MAG / Enigma2 devices, the admin line form. The Renew window shows what is added
  ("+1 month (31 days)").
- Packages: the duration is a number of **months or days**. Existing packages of N x 30 days become N months once;
  XC VM / XUI imports keep their months (and years = 12 months). Existing expiry dates are not changed.

## 1.6.41

### Changed
- **Transcode in Go: cores per channel automatic by default** (Settings > Streaming, 0 = Automatic): a transcoded
  channel may use the cores its picture needs, at most half of the server's (2 kept an HD channel far below real
  time). The picture is now encoded in several slices side by side and resized on up to 16 cores: a 1080p 50 fps
  channel made 720p went from 0.32x to real time on a 2013 Xeon. Servers still on the old default (2) move to
  Automatic once; a value chosen by the admin is kept. A channel that falls behind says how many cores it may use and
  what can help.
- **Channel order of a category: several channels at once** (like XUI): tick channels (Shift for a range, or tick all
  the ones found) and move them as a block to the top, up, down or to the bottom, keeping their order.

### Fixed
- **Restart on edit** now works like the Restart button: a stopped channel starts again and an on demand channel is
  started (it closes when nobody comes).
- **Updates page**: no false "the update did not finish" while an update still runs (the panel restarts on the new
  version before its streaming engine switched).

## 1.6.40

### Changed
- **An on demand channel never records timeshift**: it must start only when someone watches, and recording kept it
  running on its timeshift server. In the channel's form the timeshift is blocked while the channel is on demand, with
  **Switch to 24/7 and record timeshift**; in Mass Edit, turning the timeshift on makes on demand channels 24/7, and
  making channels on demand turns their timeshift off. The update turns off the timeshift of the on demand channels
  that had it.

## 1.6.39

### Added
- **Mass Edit: every option of the edit forms.** Live channels: the Map (video quality, **adaptive quality / ABR**, every
  quality for restreamers / for apps, audio tracks by language and format, subtitles), the relay tree (which server a
  server takes the channel from), Transcode in Go (copied from a channel, or off), the logo and the other categories.
  Movies and episodes: their servers (a file stays on one of the ticked servers); movies and series: age rating and
  country. Lines: server, restreamer, lock to provider, customer contact and admin notes. Everything shows in the
  before → after check and can be undone for 24 hours.
- **Manage Lines > Watching now** (like XUI): what each line plays now (channel, movie or episode, for how long, the
  server on hover), and an **Online now** status filter. Click the connections count of a line to see its connections.
- **Audio languages > Series too > Complete series only**: a series gets another language's version ("Friends [EN]",
  in "Drame [EN]") only when every episode has that language; the others stay in their language only. Once made, a
  version stays: a new episode without the language is only in the other version until a file with it arrives. Step 3
  also shows how many episodes are read.

### Fixed
- **Updates: the main server's streaming engine could not switch** ("the new streaming engine did not take over") once
  the panel had removed the internal key from the server's settings (it is kept sealed by the core): an engine started
  after that (a reboot) never linked to the panel and could not hand its viewers over. The engine now links with the key
  the core gives it, and hands it to the new engine during a seamless switch. An engine of an older version that cannot
  hand over is restarted on the new version instead of stopping the update.
- **Updates: the load balancers could get the previous engine** when the main server's update stopped half way and
  Update was clicked again: the version is now written only once the main server's engine runs it, and a stopped update
  of the main server is run again first; the other servers are never updated from a main server whose update stopped.
- **Mass Edit: adding channels, movies or series to bouquets** (Add to / Remove from) stopped with "The database refused
  this request".

## 1.6.38

### Added
- **Live Connections > connection quality** (like XUI): a square in front of each viewer of a live channel, green when it
  receives the whole channel in time, orange, red very poor (the % on hover). MPEG-TS: what its device acknowledged
  against what the channel sent meanwhile; HLS: seconds of video fetched against the seconds that went by.
- **Lists kept in the address**: search, filters (category, server…), page, page size and sort of every list stay in
  the address, so a refresh (or a shared link) opens the list as it was. A list inside a page keeps its own keys.
- **Servers / Dashboard > viewers of a server**: opens Live Connections filtered on that server; the Server column of
  Live Connections filters on it too.

### Changed
- Created channels: a new channel has no audio language chosen: every track is sent and the client's player picks, as
  before 1.6.37 (choose French or English in the Map tab); the file's default audio track (Matroska) comes first.

### Fixed
- Created channels played through another server (server tree): Now playing (4/63, title, time left) shown again.

## 1.6.37

### Added
- **AVI files in created channels**: XviD / DivX (packed B-frames included) with MP3, AC-3 or PCM sound play as they are,
  no conversion. Folders of a created channel now include their .avi files.
- **Audio language of a created channel** (Map tab): French, English or every track. Each movie / episode it plays keeps
  only its tracks in that language (its first track when it has none). New created channels start in French.
- **Servers & tree > No viewers here**: a server of a channel that only feeds the others. Example: the server that has
  the files of a created channel sends it once to a load balancer (which takes it through that server), and every viewer
  goes to the load balancer and uses its bandwidth. At least one server of the channel keeps its viewers.

## 1.6.36

### Added
- **Plex libraries as watch folders** (like XC_VM): Watch folders > Add > Source Plex, load the libraries of a Plex server
  and pick one. Movies and shows go through the usual import (TMDB, categories, language versions, duplicates). Two modes:
  the engine reads the files from Plex (the Plex token stays on the panel, players never see it), or the Plex paths are
  mapped to a folder of a NexPanel server.
- **Flussonic servers as providers**: Providers > Add > Type Flussonic (API login of the server). Check shows online /
  total streams, Import lists every stream with its online status, synced channels follow the renamed streams.
- **`nexpanel-reset-admin`**: forgot the main admin password? On the panel server, as root:
  `nexpanel-reset-admin` (new random password) or `nexpanel-reset-admin <name>`. It signs every session of the account
  out and clears its lock. Never reachable from the panel or the network.

### Security (audit)
- **Two-step login for admins** (My Account > Two-step login): a 6-digit code of an authenticator app after the password,
  each code works once; a full admin can turn it off for an admin who lost their phone (Administrators).
- Local sources (movies, episodes, channels) only ever open video / audio files outside the system and NexPanel folders:
  a source set to a settings file, a key or a database dump is never sent to a player, links included.
- Backups: downloading, uploading and restoring are for full admins only (a backup holds every password and key).
- An account tried from many addresses is locked 15 minutes (3x Maximum login attempts), on top of the per-IP limit.
- The engine never accepts an empty internal key; its debug profiler is removed.
- Domain check: never a request to a private / local address, no redirect followed except http -> https of the same host.
- The first admin password is wiped from the settings file once someone signed in.
- Known CVEs fixed: Cowboy 2.23.0 + Cowlib 2.24.0, Erlang/OTP 27.3.4.21, Go 1.26.12 (govulncheck: none).

### Fixed
- Movies and series by year (Settings > Player API): inside each year (2026, 2025, ...) the last added come first, a
  show by its latest episode (was by title), in the apps, the M3U playlist and Enigma2.
- **Movies never in series categories, shows never in movie categories**, whatever adds them (watch folder, provider
  import, API, edit, Mass edit): a category of the other kind becomes the category of the same name of the right kind,
  else it is dropped; titles already in a category of the other kind are moved at the update.
- A category that still has titles (or language versions) keeps its type: move them first.
- Movie watch folders never add a series episode ("Show S01E02") as a movie, and ignore a category of the other kind
  left from before their type changed.

## 1.6.35

### Added
- **Sort every column, like XUI**: tap any column title of any list to sort it, tap again for the other way (an arrow shows
  which); Movies, Series and Episodes also sort by Viewers, Lines by Status and Conn., and Logs, MAG / Enigma2 and
  sub-resellers sort on every page, not only the one shown.
- **Live Connections**: every column sorts; a Type column and a "Clients only / Restreamers only" filter, restreamer
  lines are marked.
- **Servers**: tap the Viewers count of a server to see who is connected to it now (line, IP, what they watch, player,
  duration) and disconnect one.

## 1.6.34

### Fixed
- **Backups (#20)**: a table created by hand with another database account (for example a copy made as `postgres`)
  could not be read by the panel and stopped every backup. Each install and update now gives the panel back ownership
  of every table, view, sequence and function of its database, so it reads and backs up all of it. A table it still
  cannot read is left out of the backup instead of stopping it.
- **Dashboard (#21)**: Active connections shows the online lines (clients and restreamers), then the live and VOD
  connections; the live count no longer adds up the viewers of the servers that relay a channel from their parent.

## 1.6.33

### Added
- **Who watches, like XUI**: tap the Viewers count of a movie, an episode or a series (Movies / Series) or of a channel
  (Live Streams): "Connected clients" lists each line with its IP and country, server, player and duration (the episode
  for a series), refreshed every 3 seconds, each can be disconnected. Works on a phone.

### Fixed
- **Audio languages**: "Read the files" saved the choices being made and applied them when the files were read. Reading
  the files now changes nothing; only Apply does, and it asks first. The automatic runs (every 6 hours, watch folder
  titles) use the rules already applied.

## 1.6.32

### Changed
- **Renaming a category**: the language categories made from it follow right away ("Action [FR]" renamed
  "Films d'action [FR]": "Action [EN]" becomes "Films d'action [EN]"); a language category renamed by the admin
  ("Action Movies [EN]") keeps its name, the audio language rules no longer change it. Movies, bouquets and watch
  folders stay linked (they follow the category, not its name).

## 1.6.31

### Changed
- **Categories > Category order** (movies and series): the order stays exactly as you set it (the audio language rules
  no longer move the language categories, e.g. "Action [EN]", back on each run; a new one is added at the end). Quick
  orders: A → Z, by language (in the order of Audio languages), languages side by side ("Action [FR]" then
  "Action [EN]"), and a position can be typed (1 puts a category first), easier on a phone.

## 1.6.30

### Added
- **Movies / Series > Audio languages** (beta). Each server reads the audio tracks of its files (no FFmpeg). Rules per
  language (any language, its name and tag): a movie with French and English tracks gets one entry per language, in
  the category of each language ("Action" becomes "Action [FR]", "Action [EN]" is made from it, French first), with
  the tag after its title and its TMDB info in that language. No transcoding and no copy of the file: each entry plays
  the same file, with its language as the first and only audio track the apps see (the other tracks are hidden in the
  file's track list, so apps that pick the highest bitrate, like IPTV Smarters, start in the right language). Options:
  titles with one language too, series too, the language of the current categories, the language of tracks with no
  language, new titles too (watch folder titles right away, the others every 6 hours). Bouquets follow.
- **Movies / Series > Viewers column**: who watches each movie, episode and series now (like XC VM).
- **Quick tools > Split movies by audio language**: every movie already added goes into the categories of its
  languages with the rules above; movies left in a series category by an older panel go back to the movie category of
  the same name.
- **Audio languages is a 3-step assistant**: 1. tick the languages (full names and number of movies), 2. your
  categories: any category can be mapped to a language (one written in its name, "Action FR", "EN | Action",
  "VF Action", "Action (English)", is found; a linked one can be given another language), they are linked ("Action [FR]", "Action [EN]", the language can be corrected, two of the same language merged; their
  titles keep their files and names and stay in that language, bouquets and watch folders follow), then the language
  of the others, 3. the options in plain words and Apply. A new title of a watch folder of such a category stays in
  its language.
- **One file per language for the same movie**: a movie already in the panel in a language (from any watch folder) is
  not added again in that language; a file in another language is added as that language's entry (no copy is made in a
  language another file already has, the copy goes when the file of that language arrives).
- **Watch folders > Categories > Split by audio language** (on by default): off, the folder's titles are not split.
- **Watch folders > Categories > Audio language**: the tracks with no language of this folder's files count as this
  language (instead of the one set in Audio languages), so an English or Spanish folder puts its titles in "Action [EN]"
  or "Action [ES]" even when the files do not say their language.

## 1.6.29

### Fixed
- **MPEG-TS sources: every packet is checked** (like ffmpeg and go-astits), no longer only the first one of each read.
  After a torn packet in the middle of a read (an XC source switching, a provider glitch), the packets that followed
  were sent to the viewers out of place (up to ~500); now a damaged packet between two good ones is dropped and the
  rest stays in place, a torn packet is dropped without the good one after it, and a lost alignment is found again on
  3 sync bytes in a row. A good packet followed by bytes that are no packet is kept, and bytes not checked yet wait for
  the next read instead of being thrown away (192 and 204-byte packets: sent on as 188 as before). A clean source waits
  for nothing: every whole packet read goes out at once, channel starts and zapping stay instant.

### Added
- **Live streams > Speed column: source errors.** The engine counts what an MPEG-TS source gets wrong (lost packets by
  the continuity counter, packets the source marks damaged, bad packets dropped, realignments). An amber badge shows
  the errors of the last 5 minutes next to the speed (the tooltip gives the details since the channel started, and per
  server when it plays on several), and the stream's log gets a warning when a source sends 20 errors or more in a
  minute (at most once every 30 minutes). Clean sources show nothing.

## 1.6.28

### Added
- **Live streams > Source column**: next to "2/5", the address (host:port, like XUI's DNS) of the source playing now
  (of source 1 when the channel is not playing), without the user:password of the link. The full source stays in
  the channel's Sources tab.
- **Live streams > search by a source address**: typing an address (`abc.xyz` or `abc.xyz:8080`) lists first the
  channels playing it now (badge "playing now"), then the ones that have it as another source (badge "in source N");
  the order chosen in the table applies within each group. Other searches are unchanged.

## 1.6.27

### Fixed
- **Backups > Keep a copy on every server**: on a distant server (high latency) a copy now and then arrived damaged
  (refused by the SHA-256 check) and the rest of the run stopped there. The files are now sent with the server's
  `ssh` command (also about twice as fast on a distant link); a damaged copy is sent once more at once, one damaged
  twice is left for the next run and the following ones still go. Each server's result shows on the Backups page as
  soon as it is done (no longer only when the slowest server is done), and the copies already on a server stay listed
  after an error. Old copies on a server are removed only once the newest backup is there.

## 1.6.26

### Added
- **Backups > Keep a copy on every server** (off by default): after each backup (scheduled, Back up now, before a
  module install), the backups kept on the main server are also sent to every other enabled server of the Servers
  page, over the panel's SSH key, into `/var/backups/nexpanel` (root only, outside the engine's folders: kept when a
  load balancer is reinstalled). A copy is checked (SHA-256) before it is kept and keeps the time the backup was made;
  old copies are removed there after the same Keep (days) as on the main server, and only once the new ones have
  arrived, so a server keeps its last copies while the main server is down. A copy deleted on a server is sent again,
  nothing is sent twice, 2 GB are always left free on each server. The page shows each server (up to date / error
  and why, copies, free space) and "on N/M servers" on each backup; "Send to the servers now" runs it at once. The
  load balancers' engine is not changed.

## 1.6.25

### Fixed
- **HLS sources are read at the pace they play, like XC VM's "read native"** (restreamers, child servers, MPEG-TS
  and HLS viewers): a downloaded segment used to go out at once, then nothing until the next one (10 s segments:
  7 to 18 s without a byte), and a restreamer or a child server with little buffer took the channel for down and
  reconnected every 15 to 40 s. Now about a segment and a half is held back and the picture goes out at its own
  speed; a segment that comes late is made up at 1.5x (like `-readrate_catchup 1.5`), more than one segment late is
  let go instead of adding delay, and the start still sends the viewers' prebuffer at once. What is held goes out
  at once when the source is changed or the channel stops. DASH / ClearKey (already paced) and MPEG-TS sources are
  not changed. When a source is really late, a restreamer line now also gets the null packet each second a child
  server already got while the channel is up (it stops when the channel is down, for its backup to take over).
  Setting "Read HLS sources in real time" (Settings > Streaming, on by default).

## 1.6.24

### Fixed
- **TV apps in a WebView read the Xtream API, the M3U and the XMLTV** (SmartOne IPTV on Fire TV, Tizen, webOS and
  other HTML5 players): `/player_api.php`, `/panel_api.php`, `/get.php`, `/xmltv.php` and the account-in-path
  `/player_api/U/P`, `/playlist/U/P`, `/epg/U/P` now send `Access-Control-Allow-Origin: *` like `/live/...` and
  `/images/...` already did, the redirect of a load balancer to the main server included, and a browser's preflight
  (`OPTIONS`) is answered `204` with the methods and headers allowed instead of a redirect it cannot follow. Without
  it the WebView dropped the `200` ("Playlist returned the error: error"). The panel's own API stays closed to other
  sites.

## 1.6.23

### Fixed
- **A refused ad break longer than the programme still listed around it no longer freezes the picture** (DASH,
  SSAI): the programme under the break was looked for in the representation listing the most time in the manifest,
  which during a long break is the ad itself, so the whole break was held as a frozen picture and silence until the
  programme came back. The programme is now the one listed outside the break, and plays under it.
- **The programme under a refused ad break no longer empties the buffer when it goes on its real time** (DASH,
  SSAI): its segments may be shorter than the usual ones (cut at the splice, 1.93 s ones), which was learned only as
  each one played; the break then listed more segments, not downloaded yet, and the buffer fell at once down to the
  end of the break while they came (seen a few times an hour on such channels: 47 s ready to 3-30 s). A segment of
  it goes on its real time as soon as it is downloaded, and the one after the break's last is downloaded with it.

### Added
- The ready-buffer alert also tells an ad break refused ahead and the programme under a break moved to its real
  time, and when the first segment missing is the programme under an ad break.

## 1.6.22

### Fixed
- **An update no longer starts the channels on the engine's built-in 30 s DASH delay**: when the panel restarted at
  the same time as the engine (an update restarting both), the new engine could not read the settings and started
  every channel it took over with the built-in defaults (30 s delay instead of the 60 s set), and kept them: a channel
  keeps its delay for its whole stream and a reconnect goes on from where it played, so those channels stayed with
  about 20 s margin to live instead of about 50 s and froze on source hiccups the others went through. The previous
  engine now hands its settings over with the channels, and the engine keeps the last settings it received on disk
  (readable by its own user only) to start with while the panel does not answer; the panel's settings still win as
  soon as it answers.
- **A load balancer whose main server address was changed in the panel asked its settings at the old address on
  every engine start** (refused), so even a plain engine update fell on the built-in defaults; the address chosen in
  the panel is now used from the first request.
- **A reconnect no longer throws away the buffer of a channel whose adaptive quality went down** (DASH): the
  segments already downloaded in the higher quality are carried over to the new connection, but the lower quality
  then applied from the start, so they were asked again in the lower one on the link that had just slowed down
  (in a test: 21 s ready fell to 2 s, 15 segments asked again). The new connection now goes on with the quality
  steps as they were: what was downloaded plays as it is, the lower quality starts at the first segment not carried
  over, like a player's buffer. The pull that ends no longer measures its cancelled downloads as the buffer.
- **An ad break served again no longer empties the buffer** (DASH, SSAI): some ad servers serve the same ad file
  in every break (same addresses, numbered from 1). The next break plays from what the first
  one downloaded, but a file played was let go 15 s later even when the next break, already listed, needed it: the
  buffer fell at once down to that break (seen every few minutes on such channels: 47 s ready to 7-27 s) and
  the files were downloaded again. A file listed again further on is now kept until it plays there.

### Added
- A DASH channel whose ready buffer falls faster than it plays (more than the time gone plus 2 segments, 4 s at
  least) tells it in its events, with what changed at that moment (new connection to the source, quality changed,
  new manifest, or nothing else) and the first segment missing (quality, not asked yet / downloading / failed): the
  cause of a buffer emptied at once shows the next time it happens.

## 1.6.21

### Fixed
- **A stalled segment is asked again on a fresh connection, like players do** (DASH channels): a download with no byte
  for 8 s is now a stuck connection: the channel's connection to that source (or proxy) is replaced and the segment
  asked again at once on the new one (OkHttp/ExoPlayer, Chrome). Before, the retry could go on the same dead HTTP/2
  connection. Connections with nothing received for 5 s are pinged and closed after 5 more without an answer.
- A DASH channel without a backup source whose manifest still answers no longer reconnects to its source before the
  stalled segment's own retry had its chance: the reconnect waits 12 s without data (was 8 s; still 8 s when the
  manifest does not answer either) and an empty buffer. Players never restart a stream for one segment.
- The segments already downloaded are kept through a reconnect to the same source (a player keeps its buffer through
  a network error): the new connection goes on with them instead of asking them again.
- **The next segment to play always comes first**: while less than half of the buffer is ready, a channel downloads 2
  video segments at a time in play order and asks the next one as soon as one ends (was up to 8 at once, topped up at
  the output's pace), and a segment a player waits for always takes the 2 places kept for it, whatever the DASH buffer
  health setting.
- Adaptive quality: a segment that comes in one burst (a small segment on a fast link) now counts in the bandwidth
  estimate, its time taken as 50 ms at least (hls.js): before, once the buffer was full of low-quality segments the
  estimate could stay at the slow link's value and the channel stayed on the low quality after the link came back.
  Every video download is measured, also the first one of a segment the output waits for.

### Added
- DASH channels count what moved their output ahead of real time, the margin to live it eats (stream stats
  `margin_moves_s`): holes in the source closed, rebuffers restarting with a fresh prebuffer, jumps (a refused start,
  an output past the longest delay), reconnections starting at the live delay. A fall of the margin by one of them,
  or in one step, is told in the channel's events with what moved (once a minute at most; a source that stops
  publishing, where the margin falls with the clock, is not). Some channels were seen playing 14 to 22 s behind live
  instead of their 60 s delay. Only pieces that went out count: a channel that never plays tells nothing.

## 1.6.20

### Fixed
- **Adaptive quality: sound and picture always together** (DASH channels given as HLS, the apps' every-quality mode
  and restreamers): every rendition now takes the main video's discontinuities, so the sound, the subtitles and every
  video quality announce the same discontinuity number for the same time (RFC 8216 6.2.4). Before, each rendition
  counted its own (a change of the channel's video quality was one for the video only): ExoPlayer (the admin's apps and
  many Android players) then lined the sound up on its own and played it one to a few seconds off. A segment
  keeps its numbers, a source going back (backup source) starts the count again for all of them at once.
- Every media playlist of these channels lists `EXT-X-DISCONTINUITY-SEQUENCE` (also 0) and dates each segment with
  `EXT-X-PROGRAM-DATE-TIME`, the same date for the same time in every rendition, so players also line the renditions up
  on it when they open the channel.
- One `EXT-X-TARGETDURATION` for the sound, the subtitles and every video quality of a channel (Apple HLS authoring
  8.2), the longest segment rounded to the nearest second (RFC 8216 4.3.3.1), and it never goes down (6.2.2): before,
  the sound could say 3 and the picture 2, and the value moved with the segments listed (3, then 5, then 3). A live
  playlist now always lists at least 4 target durations (players stay 3 behind its end).

## 1.6.19

### Fixed
- **Resellers choose the bouquets of their lines, like XC VM** (group permission "Choose bouquets per line"): the
  choices now come from the panel for each line, so a reseller or a sub-reseller can also change the bouquets of a line
  whose package is not in his group (a line the admin put in his account, a sub-reseller's line) and of a line without a
  package (its own bouquets), also on a MAG / Enigma2 box. Bouquets a line already has outside its package stay choosable
  instead of being dropped by a save.

## 1.6.18

### Changed
- **Busy ports at install**: when the HTTP or HTTPS port is already used on the server (XC_VM, nginx, apache...),
  the installer no longer stops: it uses the first free port from 25461 (HTTP) / 25463 (HTTPS), says so, and shows
  the ports at the end. Same when adding or reinstalling a load balancer or a proxy: the ports used are saved in
  Servers and written in the install log. Change them later in **Servers > Edit server**. A reinstall over a running
  engine keeps its ports.

## 1.6.17

### Added
- **Logs > Panel errors** (GitHub #19): the panel's own warnings and errors, kept 14 days, with level, place and
  message, filtered by level, dates and search. Passwords, keys and tokens are masked; at most 20 entries a second and 200 a minute.
- **Credit ledger like XC VM's Credit Logs** (Logs > Credit ledger, and Activity > Credits for resellers): the
  **Line** the credits were spent on (link to the line), **By** (who did it; resellers see "Admin" for an
  administrator) and a **Spent / Added** filter; the search also finds the line's username.
- **The reseller's own domain, like XC VM's Reseller DNS**: a reseller sets it in **My account > My domain** (with a
  test of the address), and for his sub-resellers when he adds or edits them. It is written in the links of the lines
  they create; empty = the panel's address. Admins still set it in Resellers > Edit.

### Changed
- Adding a load balancer or a proxy waits up to 3 minutes for its first heartbeat (was 1 minute), then, if none came,
  tests from that server why: main server unreachable on its HTTP port (firewall, wrong IP or port of the main
  server), engine not running (with its last log lines), or reachable but late (it turns online by itself).

## 1.6.16

### Added
- **MAG portal pages like XC VM**: a MAG / Ministra box set to `http://your-domain:port/c/` (or `/stalker_portal/c/`)
  now loads the portal itself (the Ministra 5.6 client maintained in XC_VM, AGPL-3.0, see `ministra/NOTICE.md`);
  before, only the portal's answers were there and `/c/` showed 404. `/c` without the final slash sends the box to
  `/c/`. Updates replace the pages and keep `profile.json` and `lang.json`.
- Settings > MAG & Enigma2 > **Portal theme**: Default, Emerald, Cappuccino, Digital or Ocean blue, used by a box when
  it starts.
- Access Codes > type **MAG boxes (portal)**, like XC VM: the portal at `http://your-domain:port/CODE/`, on every port,
  with the code's allowed IPs. A MAG code never opens the panel and does not lock it (only admin and reseller codes do).

### Changed
- Manage Lines and My Lines no longer list the lines of MAG boxes; they are on the MAG page, which now shows the
  green / red online dot, the line's notes and the note button like Manage Lines (the admin note to administrators
  only). Mass edit keeps the "Ministra (MAG)" filter.

### Fixed
- A channel that reconnects after its source sent nothing for a while ("nothing received for 13 s, reconnecting")
  restarted its uptime without any restart in Live streams > Restarts: every reconnect is now a restart (the ones of
  the last 7 days are counted again).

## 1.6.15

### Added
- Settings > Integrations > Cloudflare and reverse proxies > **Trusted proxies** (like Nginx `set_real_ip_from` /
  `real_ip_header`): your own reverse proxies in front of the servers, one IP or CIDR per line, and the **header with the
  viewer's IP** (Automatic, X-Forwarded-For, X-Real-IP, CF-Connecting-IP, True-Client-IP or any other header). Only a
  request coming from a trusted proxy uses the header; any other request keeps the address it comes from, so a viewer
  cannot choose its own IP. X-Forwarded-For is read from the right, past the trusted proxies and Cloudflare's addresses
  (Cloudflare, then your proxy, then NexPanel works as is). Automatic: X-Forwarded-For, else X-Real-IP, CF-Connecting-IP,
  True-Client-IP. Every server (main and load balancers) uses it: connections, bans, anti-flood, countries, logs. A
  Check shows your IP as NexPanel sees it, which address sent the page and its forwarding headers, with a button to
  trust that address. Trusting every address (/0) is refused.

### Fixed
- Several devices of one line at the same address with the same app (two TVs with the same app, VLC on several
  computers): a device changing channel opens the new one before closing the old one, and the line's oldest device
  was closed, then the next one when changing channel again quickly. Now, when such a device opens a channel on a full
  line, it has a few seconds (5 s at most) to close its old one before another connection is closed; a live MPEG-TS
  viewer whose player left is told to the panel at once (not at the next heartbeat), also across the main server and
  the load balancers. A device of another app or address still takes the oldest place at once (with the "too many
  connections" card), and the limit stays the line's.

## 1.6.14

### Added
- Module API 4: a module with `"app": true` in its module.json gets an API for the apps of the lines, called like
  player_api.php at `/module_api/ID/PATH` with the line's username and password. The main server sends these requests to
  a load balancer, which checks the line from its own copy, keeps a few seconds the answers the module marks public
  (one question to the main server for all the viewers asking at the same moment, the last answer still given for 2 min
  if the main server cannot be reached) and asks the main server for the rest over the encrypted link. The program gets
  `/app/PATH` with the viewer's line in `x-np-viewer`, never its password. The safety check shows it. See
  examples/modules/README.md, "The apps' API".

## 1.6.13

### Changed
- A source's discontinuities reach our HLS output (RFC 8216): an HLS source's EXT-X-DISCONTINUITY, and a clock that
  jumps in the middle of a stream (an encoder that restarted: more than 2 s back or 10 s ahead, ffmpeg's threshold)
  end the segment there and mark the next one, so the players start the new timeline cleanly instead of freezing. The
  33-bit clock wrap, B-frames and a lost segment are no discontinuity.
- MPEG-TS sources whose packets are 192 bytes (M2TS: a 4-byte timestamp before each) or 204 bytes (16 Reed-Solomon
  bytes after each) play, sent on as 188-byte packets like ffmpeg reads them (before: offline, or a broken picture).

### Fixed
- HLS output: EXT-X-DISCONTINUITY-SEQUENCE counts the discontinuities before the first listed segment (RFC 8216
  4.3.3.3); it only moved once the segment was dropped from memory, a while after it left the playlist.

## 1.6.12

### Changed
- HLS sources (.m3u8) cut a stuck segment like the big players: once the channel plays, a request with no answer for
  10 s (hls.js, Shaka) or no byte for 8 s (ExoPlayer, XC VM) is asked again at once (before: up to 30 s on the last
  picture, 20 s without an answer). A slow segment that keeps bringing bytes is never cut; opening a channel keeps the
  usual timeouts (a provider starting its channel on demand can take a while).
- HLS sources use the other proxies of their group like the DASH ones: a request whose proxy is down, or that brought
  nothing by it, is asked again by another proxy of the group, which the channel keeps (before: an HLS channel stayed
  stuck on a dead proxy). A proxy counts a failure only when another one answered in its place; 3 and it is set aside
  5 min for every channel.

### Fixed
- Settings: the hint of "Retries per source" gives the real pace of a DASH channel without backup (asked again every
  0.5 s, each attempt with 3 to 5 s).

## 1.6.11

### Changed
- **Backup sources, like XC VM, in seconds and only when sure** (MPEG-TS, HLS, DASH, audio): a source counts as stalled
  once nothing at all came for 8 s past when something was due (HLS: the next segment; a slow download still brings
  data, so a slow segment never switches) and the viewers' buffer is empty (DASH: under 5 s ready). It is then asked
  again once, with 3 s to bring something, and the next source starts at once otherwise (about 11 s from the last byte
  instead of 3 attempts of 15 s: about 1 minute with the default settings); the viewers keep their connection. A source that refused, or stalls
  again within a minute, gives way at once. A reconnected HLS source goes on after the last segment played: a playlist
  that stopped moving brings nothing new and gives way.
- **DASH without backup comes back within seconds**: once its buffer runs out with nothing coming, it is asked again at
  once, then every 0.5 s, each attempt with 3 to 5 s to bring something (instead of waiting a minute on a segment, then
  longer and longer): it plays again seconds after its source is back (10 min of that after the last data, then the
  usual pace). A reconnect that does not even get the manifest by its proxy (a proxy that hangs gives no error to fail
  over on) has the next one go by another proxy of its group; 3 such in a row set that proxy aside 5 min.
- **At most 8 s between attempts within 10 min of the last data** (all channels, like XC VM's puller), instead of up to
  2 minutes once every source failed; Settings > Down channel retry still sets its own pace.
- **The picture comes back seconds after the source** (DASH): an output that ran dry close to live resumes once the
  viewers' prebuffer + 8 s are published again, instead of holding its frozen picture (up to 30 s) until the whole
  buffer (dash_buffer_s) is rebuilt. It goes on with that margin to live.

### Added
- **Editing a MAG / Enigma2 box edits its line, like XC VM / XUI**: besides the MAC address, the box's window shows the
  line's fields (enabled, username, password, reseller, package, expiry, connections, bouquets, formats, IP / user agent /
  provider locks, forced country, server, anti-block, trial, restreamer, contact, notes, admin notes) and saves both. A
  reseller gets the fields of My Lines his permissions allow.
- **Outage lines in the channel's logs**: while a source gives nothing, one line every 30 s (every 5 min after 5 min, hourly
  after an hour) with how long, the failed attempts and failed segment requests meanwhile, the last error and the proxy it goes
  by (its name in Proxies; the panel sends the engines the names only, by a hash of the address), and one line when it
  answers again.

## 1.6.10

### Fixed
- **Series follow "Newest first"** (Settings > Playlists & API > Movies and series, `vod_sort_newest`): the player API
  `get_series` ignored it and listed series in bouquet or alphabetical order, so apps following the server's order
  showed the oldest series first. Now, like XC_VM, the series whose latest episode was added last comes first (a
  series getting a new episode goes up), then the newest series. The year sort still comes first when it is on.
- Series' `last_modified` (`get_series`, `get_series_info`) is the time of their latest episode, like XC_VM, so the
  apps' "Recently updated" lists follow new episodes.

## 1.6.9

### Changed
- **Duplicate streams in legacy apps** (#18, like XC_VM's "Duplicate Streams in Legacy Apps"): Settings > Playlists &
  API > Xtream API & playlists, for live channels, movies and series; it replaces 1.6.8's "List movies and series in
  their extra categories". **Off by default, like XC_VM**: when an app asks the whole list, a channel, movie or series
  of several categories is given once, in its main category, so All, Recently added and search show no doubles. An
  app asking one category (`category_id`) always gets everything in it, extra categories included (#16). On: the
  whole list gives the item once in each of its categories, for apps that file the whole list by category themselves
  (XCIPTV…): every category is full there, and their All, Recently added and search show it once per category.
  Note: live channels were listed once per category in the whole list until now; turn the setting on to keep that.

## 1.6.8

### Added
- **Restreamers' apps pick their own quality** (beta): on a restreamer's NexPanel, Edit > Map > Sent to clients >
  **Every quality for apps** now also works on an HLS source with several qualities, such as a NexPanel channel with
  "Every quality for restreamers" on for the restreamer's line. The apps of the restreamer's Settings > Streaming >
  Apps that get every quality get every quality in the channel's HLS link (.m3u8), up to the channel's quality, and
  each app's player picks the quality it needs: one app can play 720p while another plays 480p. The restreamer's
  server relays each quality from the source on the channel's own connection (still one connection at the source)
  and downloads each segment once for every app watching it. Other apps and the MPEG-TS link keep the quality the
  channel plays. Live Streams' "ABR apps" badge shows how many qualities the apps use now.
- **List movies and series in their extra categories** (Settings > Playlists & API > Movies and series, on by
  default): on, the player API lists a movie / series once in each of its categories (1.6.6, #16). Off, once in its
  main category only, for apps whose "Recently added" or "All" lists show the extra copies twice (XCIPTV merges every
  category without removing the doubles). `category_ids` always lists every category.
- **Live streams shows each channel's adaptive modes**: next to the name, "Adaptive" (with the quality playing now),
  "ABR restreamers" (every quality for restreamers) and "ABR apps" (every quality for apps), each with its explanation
  on hover, so the three modes of Edit > Tracks are seen without opening the channel.

## 1.6.7

### Added
- **Several ports per server** (#15): Edit server > Extra HTTP ports / Extra HTTPS ports (up to 10 each, separated by
  commas) on the main server and the load balancers. The server answers on them like on its main ports (HTTPS ones once
  an SSL certificate is installed); playlists and the player API keep giving the main ports. A new port opens at once,
  a removed one stops taking new connections and viewers already watching keep playing; the ports are kept across
  engine updates and restarts, opened in the load balancer's firewall (ufw, when active) and closed to the public with
  the other edge ports on a load balancer behind gateways. Edit server shows each extra port open or not.
- **Panel ports** (#15): Edit main server > Admin & reseller panel > Only on the ports picked below. The panel pages and
  the admin, reseller and login API answer only on these ports; the other ports serve the viewers only (streams, apps,
  playlists, guide, MAG, Enigma2, the XC-compatible APIs). While none of the picked ports is open, every port shows the
  panel, so a busy or closed port never locks the admins out.
- **Clear client logs** (#17): Logs > Client logs > Clear logs deletes every entry, or only the entries the search and
  filters show ("Delete these entries"), after a confirmation; also in Quick Tools > Logs > Clear client logs. Each
  clear is written to the activity log.
- **Mass Edit > Episodes lists every episode** at once, the newest first, with filters: series (then season),
  category of the series (main or extra), bouquet (or in no bouquet), server, container and enabled. "Everything
  matching the filters" takes them all, on every page.

## 1.6.6

### Fixed
- **Player API: movies and series in several categories** (#16): `get_vod_streams` and `get_series` list a movie /
  series once in each of its categories, with `category_id` set to that category (the main one first), like
  `get_live_streams` already did. Players that file VOD by `category_id` alone (XCIPTV, Smarters...) showed the extra
  categories (e.g. Year + Genre) empty; asking for an extra category now returns its movies / series with that
  `category_id`. `category_ids` still lists them all; `get_vod_info` keeps the main category.

## 1.6.5

### Added
- **Every quality for apps (beta)**: Settings > Streaming > Apps that get every quality lists apps by a part of their
  user agent (one per line, any case). On the DASH channels with "Every quality for apps" on (Edit > Map, or Map for
  many channels), a line watching from one of these apps gets every quality of the source in the HLS link (`.m3u8`),
  up to the quality chosen in Map: the app's player picks the quality to its connection (adaptive bitrate). Still one
  connection; other apps and the MPEG-TS link keep one quality. Load balancers included.

## 1.6.4

### Added
- **Logs > Client logs**, like XC VM's Client Logs (GitHub #14): each refused connection attempt of a line, on every
  server: wrong username or password, line disabled or expired, IP / app / internet provider / country lock, VPN or
  server addresses, too many connections, output format, content not in the line's bouquets... for streams (live,
  catch-up, movies, series), the player API, playlists, the TV guide, MAG and Enigma2 boxes. Each entry has the reason,
  the username and password tried, the full address asked for, the IP and its country, the app, the server, and how
  many times it was tried (the same attempt within 2 minutes is one entry). Filters by reason, request, line, server
  and dates, and a search. Settings > Logs > Keep client logs (days), 30 by default, 0 = not logged. Admins only.

### Fixed
- **Dashboard: every disk of a server** (GitHub #13): a server with storage mounted apart (a RAID or disk under /mnt,
  a network share...) showed only its system disk. Its card now shows all its disks together, then each disk (path,
  % used, used / size). Memory, system, container and snap filesystems, small boot partitions and the same disk
  mounted twice are left out. The disk alert watches the fullest disk and names it.

## 1.6.3

### Added
- **Status cards instead of the status videos**: Settings > Status videos, each status (channel offline, line
  disabled or banned, subscription expired, expiring soon, too many connections) shows a card (title, message, style,
  with a preview) or the video. A new installation starts with the cards and default words the admin can change; an
  update keeps the videos until the admin chooses the cards (the Too many connections card of 1.6.2 is kept as
  written). With load balancers, they show the cards, never the main server.
- **Bouquets: move several items at once**. In a bouquet's "In this bouquet" list, select items (click, Shift+click
  for a range, or search then Select all) and move them together: to the top, to the bottom, up, down, to a position,
  or by dragging one of them; or remove them.
- **XAccel stream API: the source's refusal**. `/xaapi/stream/stats` gives `source_error` (`401` / `403` while the
  channel's source refuses it: an expired address or token, MPEG-TS, HLS and DASH) and `source_error_since`, a few
  seconds after it starts, often while the channel still plays from its buffer. Scripts that renew addresses can send
  the new one at once instead of waiting for the channel to go down.

### Fixed
- **Max connections at one address**: two devices at the same address watching the same channel counted as one
  connection, so a one-connection line played on both. A connection is now the line + address + app + content, like XC
  VM (and each MPEG-TS stream, so two identical devices on one channel are two connections too).
- **Too many connections: the device closed by another device sees why**. On a full line the newest connection still
  wins at once and closes the oldest (XC VM). When the admin chose the "Too many connections" card, the device closed
  for another device first sees it on its own picture for 10 seconds (MPEG-TS and HLS, H.264 channels), then its
  connection closes: a player that does not come back stays on the card instead of a frozen picture. Coming back, it
  is a new connection and wins, as in XC VM. The same device changing channel, restreamer lines, or no card set:
  closed at once as before.
- **Load balancers closed the wrong connection on a full line**: the oldest of the line instead of the same device
  first (same app and address, then same address), as the main server does.

## 1.6.2

### Added
- **Logos and posters saved on the server**, like XC VM and XUI.one: a channel's logo, a movie's or a series' poster
  and backdrop, an episode's image can be a file of the logo folders (Settings > Playlists & API > Logo folders,
  /var/lib/nexpanel/logos by default, one folder per line), given by its full path, its name (sport/tf1.png) or as
  imported from XC VM / XUI (s:1:/images/tf1.png). Apps get it from the server at /images/<name> (player API, M3U,
  XMLTV, Enigma2, MAG); addresses stay as they are. Only PNG, JPEG, GIF and WebP pictures of these folders are served
  (8 MB at most), nothing else of the disk. The panel's lists show them too.
- **Lines: Select all and Deselect all bouquets** in a line's form (the order of the bouquets already chosen is kept).
- **Too many connections: a card instead of the video**, if the admin wants (Settings > Status videos > Too many
  connections > Show a card instead of the video): his title, message and style, with a preview. Like the video, it is
  the same card for everybody, made once ahead (again when its text changes). It is shown exactly where the video is,
  like XC VM's "connected" video: to the place refused by One IP per line at a time, or when the line has no connection
  left (MPEG-TS, HLS, movies). With load balancers, a load balancer shows the video or the card (the main server sends
  the viewer there with a signed address), never the main.

### Fixed
- **Max connections: a viewer replaced by a newer connection could come back without being counted**, and both places
  then kept playing on a one-connection line. It is counted again and the line's limit holds, like XC VM: the newest
  connection wins and the older one is closed. With One IP per line at a time, the IP of the line's oldest connection is
  the one accepted (XC VM), another IP gets the "Too many connections" video or card.
- **Status videos in HLS from a load balancer**: the clip itself (after the playlist) was fetched from the main server;
  the load balancer sends it now, as it does for MPEG-TS. With load balancers, the "Too many connections" video of a
  channel the main server carries also comes from a load balancer now, like the other status videos.
- **Adaptive quality (beta) on a link that comes in bursts**: after going down, the segments of the higher quality
  already on their way no longer empty the buffer (the picture no longer stops a few seconds), and the quality stays
  down while the link only carries the lower one.
- **Import a panel: XC VM and XUI.one dumps in every form** are read like XC VM's own restore: a dump made with
  --databases or --all-databases (CREATE DATABASE / USE of any name, the MySQL system databases skipped), table names
  with their database, CREATE TABLE IF NOT EXISTS, INSERT IGNORE. A file that is not one of them says what it holds (an
  Xtream Codes backup, the first tables it has).
- **Server tree: a child server no longer drops a parent's channel whose source has long segments** (GitHub #11). With
  an HLS source of 6-10 s segments, the parent's data comes a segment at a time: the child saw no data for the stall
  time and logged "parent server failed: no data (stalled)", reconnecting every few seconds. While the channel plays
  on the parent, the child now gets a null packet each second without data (dropped there, the viewers never get
  them), and the parent tells how far apart its data comes: the child counts its stall time only once the parent no
  longer has the channel either, then falls back as before.
- **Backups: a backup can be sent back** (GitHub #12). A .dump downloaded from the Backups page (this panel before a
  reinstall, or another NexPanel) is uploaded by parts with Upload a backup, checked, listed, then restored with
  Restore. A backup of an older version gets the tables of this one after the restore (the installer now keeps its
  schema). Sent to Import a panel by mistake, it is named ("This is a NexPanel backup...") instead of "not an XC_VM /
  XUI.one database backup"; ZIP, TAR, xz, bz2, 7z, rar and zstd archives are named too, and a dump without panel tables
  shows the first error of the reader.

## 1.6.1

### Changed
- **Adaptive quality (beta) measures like hls.js, dash.js and ExoPlayer**: the wait for a server's first byte is no
  longer counted as bandwidth. It is measured apart (per segment: the whole wait when segments come one at a time,
  overlapping when several download at once) and taken off the segment's time when choosing a quality (dash.js
  ThroughputRule, hls.js fetch time). A source behind a proxy that answers late no longer looks like a slow link, and
  a low quality's small segments no longer keep the channel down there when the link carries more. The quality-change
  message shows the wait ("0.7 s waiting for each segment") when there is one.
- **Back up after 30 s** of stable bandwidth instead of a minute (a quality whose downloads failed stays excluded for
  a minute, like ExoPlayer). Going up no longer waits for downloads to be fast when the buffer is full: the server's
  wait is already in the estimate.
- **The admin's buffer decides when the quality may go down**: under half of the DASH buffer set in Settings (or the
  live delay profile's, Auto's for each channel), instead of a fixed 25 s. With 120 s, a link that no longer carries
  the quality makes it go down at 60 s ready (time left to fill the buffer again); a short cut the buffer covers
  changes nothing. A single pause of the link no longer takes the quality down while the buffer holds; repeated
  pauses still count. "Almost empty" (one more step down at once) stays 8 s, the time to the next decision (a quarter
  of a buffer under 32 s), like hls.js and dash.js whose emergency rules are a time, not a share of the buffer.

### Fixed
- **Import list: lists over 80 MB** stopped while reading, without an error (the page sent the list inside a JSON of
  at most 32 MB, the reading took over two minutes and the connection was cut). The file / pasted list is now sent as
  it is (up to 512 MB, a clear error above), read about 5x faster (a 97.8 MB list of 345,000 items: 11 s), its lines
  in Latin-1 read too. The items stay on the panel for an hour: the page gets them without their links and imports the
  ticked ones by parts of 5,000 with a progress bar (345,000 items: about 16 s). Ticking a list of this size no
  longer freezes the page. Links already added are found by an index (`movies_source_hash`, `episodes_source_hash`).
- **XC VM backup import: MAG and Enigma2 devices** now go to MAG & Enigma2 (on their line, with their lock and device
  ids) instead of staying plain lines.

## 1.6.0 (beta features)

### Added
- **Every quality for restreamers (beta)** (Live stream › Map and Map for many channels, DASH sources with several
  qualities, off by default). On a channel the admin opens, restreamer lines get every quality of the source in the
  channel's HLS link (.m3u8), never above the quality chosen in Map, nor above what the channel plays when adaptive
  quality has lowered it. Other lines keep one quality.
- **The restreamer turns it on per channel**: on its own NexPanel, a channel with Adaptive quality on asks for every
  quality and switches to the one its connection carries. Without it (or with other restream software) the channel
  gets one quality as before, and a backup source with a single quality plays normally.
- **Adaptive quality (beta) for HLS sources** with several qualities, such as another NexPanel's channel opened to
  restreamers: the quality changes without restarting the source. A segment that would arrive far too late is
  dropped mid-download and taken again at a lower quality.

### Fixed
- **Adaptive quality going down lost about 2 s of picture** when the new quality decodes further ahead (720p60 to a
  30 fps quality, or more B-frames): its first segment was taken for one already sent and skipped, the picture froze
  while the sound went on. It now plays at once. Sound and picture stay in sync through every change (measured on a
  live channel: 0 ms between them before and after each change).
- The HLS qualities given to restreamers decode their key frame at the same time before it shows, whatever their
  frame rate or B-frames: a restreamer changing quality keeps decode times going up.
- README: the HLS output of a DASH channel carries the chosen quality (with every audio track and subtitle), not
  every quality.

## 1.5.1

### Fixed
- **Adaptive quality (beta) measured the connection too low and went down further than needed.** The engine downloads
  several segments of a channel at once, and each one only gets its share of the connection: on 3 Mb/s with 4 at once,
  each saw 0.75 Mb/s, so a channel offering 180p / 480p / 720p fell to 180p. The bandwidth is now measured for the
  whole channel (all its downloads together, as the bytes come), so on 3 Mb/s it goes straight to 480p, then up again
  or further down as the connection changes.
- Adaptive quality no longer goes down when the connection is not the cause: a short buffer kept short by the source
  itself (segments published late, a short live window) is not helped by a lower quality, and the quality now stays.
- **The installer repairs a server that refuses HTTPS** (GitHub #10): when a download fails on the certificate or the
  secure connection, it sets the server's clock from the internet when it is wrong and puts the trusted certificates
  back (from Ubuntu's own mirrors), then tries again. GitHub only answers over HTTPS, so there is no plain HTTP install
  (it would not be safe either); when PostgreSQL's site refuses HTTPS, its repository is used over HTTP, its key being
  checked against its known fingerprint and every package by apt. When GitHub cannot be reached at all, the installer
  explains how to install from the downloaded files (`--file`). See "When the install command fails" in
  docs/installation.md.

### Changed
- Adaptive quality: going down picks a quality that leaves room to fill the buffer again (80% of the bandwidth at
  most); downloads of the quality left that are still far from done are dropped, so the new quality comes sooner; one
  more step down follows after 2 s when the buffer is almost empty; going up needs the bandwidth held over the last
  minute (a short burst no longer takes it up); a channel that reconnects to the same source within 2 minutes starts
  again at the quality it had, not at the top one.

## 1.5.0

### Added
- **Content > Import list**: an M3U / M3U8 list (its URL, pasted, or a .m3u / .m3u8 file) adds live channels, movies
  and series. Choose the types to add and tick the items; "Create the categories automatically" makes one category per
  group of the list (an existing category of the same name and type is reused, whatever its case), or choose one per
  type. Live channels start on demand (or always on), on the servers ticked (the load balancers by default), with the
  list's logo and guide id; links already in the panel are skipped. Each admin only adds the types he may manage.
- **Proxies > Channel sources > Proxy groups**: put proxies in a group (e.g. all the proxies of one country in "RO / ES"). A
  channel keeps its own proxy; when that proxy fails, the other proxies of its group take over (Settings > Streaming >
  Proxy failover / Proxy switching). A proxy is in one group at most (its form or the group's form); a proxy in no
  group has no backup. The old rule (same name, another number) is gone: create your groups after the update.
- **Edit stream > Sources: a proxy per source.** Next to each source: Channel default (the channel's Source proxy, as
  before), Direct (no proxy), a proxy (its group taking over when it fails) or a proxy group (the channels are shared
  out among its proxies, the others taking over). It is used only while that source is the one played: a direct
  source 1 never touches the proxy, a geo-blocked backup goes by its proxy only once the engine switches to it, and back
  to direct when source 1 returns. Source tests and the Map scan use it too. Existing channels do not change. The
  load balancers need 1.5.0 too (with "update the load balancers" on, they follow the main).
- **Live Streams: an "Adaptive" badge** on the channels with Adaptive quality (beta) on, with the quality playing now.

### Fixed
- The backup proxies reached only the channels started 24/7 or reloaded: a channel started by a viewer (on demand),
  and any channel started from a load balancer's local copy, had none until its next reload.
- **Live stream > Map: scanning an MPEG-TS source no longer leaves an empty page** (GitHub #9). The engine sent no
  lists for a source with a single program; the page now shows "This source sends a single program: there is nothing
  to choose", with an engine of any version.
- **Banned and expired viewers get their video from a load balancer, never from the main**, like the cards: a viewer
  refused at the main of a cluster is sent to the least loaded load balancer, which refuses him too and plays the
  video. No load balancer online: the refusal without the video. A server without load balancers plays it itself; the
  other videos (channel offline, too many connections, subscription expiring soon) already came from the server that
  carries the channel.

### Changed
- **Lines: the notes show in the list**, under the username (first line; the whole note on hover, also on the note
  button), like XC VM: no box to open to read them. Admins see their private note too, resellers never.
- **Lines: a green / red dot before each username**: online now (at least one connection; the count on hover) or
  offline. Admin and reseller lists.
- **Editing a line: the Enabled switch is the first field** (admin and reseller forms).
- Adaptive quality (beta) says what it is for in the Map tab and in "Map for many channels": a slow server connection
  or segments arriving too slowly, to keep the stream from cutting; not a quality adapted to each client.

## 1.4.0

### Added
- **Live stream > Map > Adaptive quality (beta)** (per channel, off by default; also in "Map for many channels"): for a
  server with a slow connection, or whose source's segments arrive too slowly. It is not a quality adapted to each
  client: it keeps the stream from cutting. A DASH / ClearKey channel whose source has several qualities steps down
  for all its viewers when its buffer runs low because the source cannot be downloaded fast enough, and goes back up
  once the buffer is full again, without a restart and without the viewers noticing more than the new quality. Aligned with the big
  players: Shaka's bandwidth estimate (two averages, the lower one; up below 85 %, down above 95 % of it, 8 s at least
  between changes), ExoPlayer's buffer rules (down only while the buffer empties under half its size, up only with a
  full buffer a minute after the last change, never back to a quality whose downloads failed in that minute) and their
  way of switching: what is already downloaded plays as it is, only the next segments come in the new quality (a
  download of the quality that cannot keep up is not waited for, dash.js AbandonRequestsRule). Never above the quality
  chosen for the channel, only qualities it can decrypt, only segments starting at the same time in both qualities.
  **The frame rate is kept when the source allows it**: from 60 fps it steps down to a quality still at 60 fps first
  (1080p60 -> 720p60 or 540p60 before 720p30) when one fits the measured bandwidth and keeps 2/3 of the height of the
  30 fps choice, and it never goes up to a lower frame rate (hls.js); a source without another 60 fps quality goes to
  30 fps only when nothing else keeps the picture going.
  The scan shows the switch only for a DASH source with two qualities or more. Each change goes to the channel's log
  with the buffer, the measured bandwidth and the frame rates (some sources halve it on the lower qualities, e.g.
  1080p at 60 fps, 720p at 30 fps); the engine stats show the quality playing.

### Changed
- **Choosing another video quality for a playing DASH / ClearKey channel no longer restarts it**: the next segments
  come in the new quality on the same session, its viewers stay.
- DASH trick-play tracks (fast-forward thumbnails, e.g. 1 picture every 2 s) are no longer listed as a video quality.

### Fixed
- **A scheduled restart now starts a DASH / ClearKey channel over like a new one**: new connections and cookies to the
  source and its init segments asked again (before, the session was new but the old connections, cookies and init
  segments were kept). Its viewers stay on it.

## 1.3.6

### Changed
- **Settings > Streaming > DASH buffer (seconds)** replaces the DASH live delay (requested): DASH / ClearKey channels
  download that many seconds ahead and play the same number of seconds behind live, from 6 to 120 s (30 s after the
  update). A source that sends nothing for less than the buffer no longer reaches the viewers: before, the read-ahead
  stopped at 30 s whatever the delay. About 1 MB of RAM per second for each 1080p channel; the segment cache of a
  channel grows with it. The latency profiles do the same: Stability 60 s, Balanced 36 s, Low 20 s, buffer and delay.
- **DASH / ClearKey: no restart on a late segment.** When the buffer runs dry, a channel now waits on its last picture
  for the buffer's length (the stall timeout at least) on the same session and position, like dash.js, Shaka and
  ExoPlayer rebuffering, instead of restarting the whole channel after the stall timeout (manifest, init and keys asked
  again through the slow path). It plays on the moment the segment arrives.
- **Settings > Streaming > Proxy failover (failures only)**, on by default: a channel whose proxy fails (unreachable,
  or Bad Gateway because it cannot reach the source, e.g. a WARP tunnel without Internet) goes by another proxy of its
  group, and the failing proxy is set aside 5 min (dash.js / Shaka base URL failover). A slow proxy keeps its channels
  and their duplicates; "Proxy switching inside a proxy group" (also on lateness) stays off by default. A proxy that
  refuses the connection no longer counts as the source refusing it.
- DASH segment retries follow Shaka (1 s, 2 s, 4 s, fuzz 0.5; the manifest keeps dash.js' quick retries) and a DASH channel whose sources all failed is asked again like
  go2rtc (1 s five times, 5 s five times, 10 s ten times, then every minute instead of up to 2 min).


## 1.3.5

### New
- **API > Reseller API keys > Address shown to resellers**: the administrator picks which of the main server's
  domains every reseller sees for the Trial / Line API in its My account (Automatic = the address the reseller signs
  in with). Only the address shown changes: the panel's other addresses keep answering the API. A domain behind
  Cloudflare is marked: Cloudflare can block or challenge the calls of websites, shops and bots, so a domain that
  points straight to the server is the safer choice.
- **Manage Lines > IP / ISP column** (requested): the IP of the line's newest connection with its country, and the
  internet provider below it; a line not watching shows its last IP and provider in grey. Resellers see it when their
  group may view connections.
- **Select all, on every page** (requested: "mass delete more than 250 channels"): once the whole page is ticked, the
  bulk bar offers "Select all N matching" (the search and filters), and Delete, Enable, Disable and the other bulk
  actions apply to all of them. Deleting many channels stops them with one message per server.

### Fixes
- **Emptying a line's username or password in Edit gives it a new one** (reported), like a new line, instead of
  saving it empty. Resellers get one of their group's minimum length.
- **"The streaming engine could not draw the card" says why** (reported): the message names each load balancer that
  could not draw it and the reason (its engine is older than the main's: update it, it answered an error, or the main
  server cannot reach it).
- **Automatic EPG: a channel no longer stays on a wrong, empty guide channel** (reported with an "NHL TEAM"
  category): channels added from a provider came with the provider's guide id ("ppv.5202") and kept it because it
  exists in the guide, even with no programme and another name, while their own channel ("CalgaryFlames.nhl") was
  there. A channel keeps the guide id it has only when that one has programmes and fits its name; otherwise the
  guide's own match replaces it (never by a channel without programmes). Fixed at the next guide update, or at once
  with Automatic match.
- **Between twins of a programme, the one with programmes is chosen** ("CBC HD" empty, "CBC" full: "CBC").
- **Glued guide names are read as words** ("CalgaryFlames", "NatGeoWild"): better matches and suggestions.

## 1.3.4

### Fixes
- **Reseller API keys refused with 403** (reported): the Trial / Line API now also reads the key and the other fields
  from a JSON body and a multipart form (only the address and a classic form were read, so the key was "missing").
- **A wrong or missing key is said so**: `INVALID_API_KEY` / `API_KEY_REQUIRED` (401) from any IP, instead of
  `IP_NOT_ALLOWED` (403) that made resellers look for an IP problem. A valid admin key from another IP and a reseller
  key outside its own allowed IPs are still refused with `IP_NOT_ALLOWED`.
- **An API call sent to a load balancer's address with POST** reaches the panel with its form (307 instead of 302,
  which made the caller send it again without its form).

## 1.3.3

### Fixes
- **Automatic EPG finds far more channels** (reported: a guide set on a category, and channels that are in the guide
  still not found). Measured on a real panel (5,100 channels, 67 guides): 52% of the channels were found before,
  87% now, with no more wrong matches.
- **Local US / Canadian stations by their call sign**: "US : MI GRAND RAPIDS WOOD" finds "WOOD-DT" (the main
  station before its low-power repeaters).
- **Long country prefixes and tags are ignored**: "CHILE : ", "LAT DEPORTE | ", "[RAW]", "(PR)".
- **East / West feeds**: a West channel takes the Pacific guide when there is one (else the main one), an East
  channel the main guide.
- **Same names written differently**: "Sports" / "Sport", "One" / "1", "Television" / "TV", "Nat Geo",
  "SkySp", "Crime + Investigation" / "&", guides named "Canal X (Country)", a guide name with or without "TV" /
  "Channel" / its country ("AMC" finds "AMC Canada HD").
- **Fewer wrong guesses**: a "+1" channel never takes the guide without "+1" (and the reverse), "Fox Sports 1" no
  longer takes "Fox Sports" when the guide has numbered ones, a close name with another number or a missing word
  is left to review.
- **A trial line renewed with a paid package becomes an active line** in every way (admin and resellers): the
  Renew button, Mass edit, the line API, and now also the admin's Edit window when a paid package is chosen (the
  Trial switch turns off at once; back to the line's own package puts it back).
- **A channel in several categories** follows the guide of its main category, else of the first of its other
  categories that has one.

## 1.3.2

### Fixes
- **The renewal card is seen by viewers who zap** (reported: a client with 2 days left, watching a channel a few
  seconds then changing channel, never saw the card). The card waited 3 seconds of real time at the live edge, while
  a viewer starts a prebuffer behind live (10 seconds by default): it came about 13 seconds after his picture, and
  the day's card was counted as soon as the channel opened, even if he left before.
- **The card now comes 3 seconds after the channel's picture** on the viewer's screen (on the channel's own clock,
  the prebuffer counted) and lasts its seconds, MPEG-TS and HLS.
- **Counted once seen**: the day's card counts only when the viewer still watches a few seconds after it began. A
  viewer who zaps before, or who is on a channel that cannot show it (not H.264), gets it on his next channel; once
  seen, not again that day. Same on the load balancers and on a server without load balancer.
- A renewal card not made ahead yet (the first viewer of a new card) also comes at the right moment.

## 1.3.1

### Fixes
- **Restart starts the channel again from its first source** (Streams > Restart, also on a phone): after a switch to
  a backup source, Restart used to start it again on that backup, so it seemed to do nothing; it now does what
  Stop then Start did, without cutting the viewers. The row shows "Restarting" then "Online". Scheduled restarts and
  Quick Tools restarts also start again from the first source.

### Renewal Cards (beta)
- **Optional, off by default** (also after an update from 1.3.0): Announcement Cards > Renewal cards > "Renewal
  cards are on / off" turns them on or off on every server. While off, no card is shown (the admin's included),
  every client gets the server's message, the resellers see their Renewal Card tab greyed with a message, and the
  streaming servers keep no card in memory. Cards already written are kept.
- **The renewal card is in My Account > Renewal Card**, for the admin (his card for the clients without a reseller)
  and for every reseller.
- **Cards waiting for approval are shown in the top bar, next to Cards** (the number waiting; a click opens them).

### Cards never on the main server of a cluster
- With load balancers, the pictures (page previews, sent cards) are drawn by an online load balancer (the least
  busy one), never by the main; each load balancer makes and plays the cards of its own viewers. A server without
  viewers makes and keeps no card. A panel without load balancer does everything on its single server.
- **Measured** (docs/cards.md): 100 viewers at the same time on one channel, a card costs about the same CPU as the
  channel itself; HLS needs about 2 MB of memory per viewer during the card, given back after it.

## 1.3.0

### Announcement Cards (beta)
- **A message on the screen of the viewers you choose** (Announcement Cards, top bar link "Cards"): the admin
  writes a title and a message, the streaming server turns it into a picture (3 styles, accents, your service name)
  and shows it for 5 to 60 seconds (15 by default) over the live channel, then the channel comes back live. The
  sound goes on. Nothing is transcoded: the picture is encoded once per card and channel size, then only the video
  packets of the chosen viewers are swapped.
- **Who gets it**: chosen lines (every device of the line), the clients of chosen resellers (with their
  sub-resellers) or everyone; only some channels or categories if you want. "Who gets it now" counts the viewers
  before sending.
- **MPEG-TS and HLS**, including the HLS of DASH channels, on every load balancer.
- **MAG boxes on films / series** get the text as a box message (other apps cannot be paused by the server, so
  films and series are only reached on MAG boxes).
- **Exclusions**: apps by user agent, and restreamer lines (left out by default when sending to everyone or to a
  reseller's clients).
- **Sent cards**: the last 5, with their picture and Status (shown, back to the channel, not possible and why).
  Nothing piles up on the servers: a card's picture leaves the streaming servers once its viewers had their time,
  and older cards leave the database.

### Renewal Cards (beta)
- **Each reseller makes his own renewal card** (Reseller > Renewal Card): shown over the live channel (MPEG-TS and
  HLS) to his clients whose subscription ends soon, instead of the server's "subscription expiring soon" message
  (Settings > Status videos: same number of days, once a day per line; trials and restreamer lines never get it).
  A sub-reseller without a card leaves his clients the server's message.
- **The reseller writes all of it**: title, message, style, seconds on screen, his logo (PNG / JPG), up to 8 contacts
  (website, phone, WhatsApp, Telegram, Facebook, Messenger, Instagram, TikTok, email or anything else), each with the
  name he wants on the card, a QR code to one of them, and the days left in English, French, Spanish, Portuguese or
  German (or not shown). The preview is drawn by the streaming server.
- **The admin's own card** (Announcement Cards > Renewal cards > My renewal card) for the clients without a reseller.
- **Approval** (on by default, one switch): each change of a reseller's card waits for the admin; meanwhile his
  clients see his last approved card, or the server's message if none was approved yet. The top bar shows how many
  cards wait. The admin sees the card shown now and the one waiting, approves or rejects it with a reason the
  reseller reads, and can turn any reseller's card off. Turning approval off shows the changes waiting.
- **Made ahead**: as soon as a card is published, every streaming server makes it for each day left (for example
  7 days to 1 day) in full HD and HD (and the other sizes its channels use): a viewer gets a picture already made.
  About 1.7 MB of memory per card on each server; a card turned off or changed leaves the memory.

## 1.2.188

### Fixes
- **Allowed IPs belong to each reseller's key, not to the address**: every reseller uses the same API address, so
  a Reseller API address (`/CODE/trial_api`) no longer filters by IP; each reseller limits their own key in My
  account (or the admin in Resellers > Edit > API key). Without allowed IPs a reseller key works from any IP.
  Admin API addresses keep their allowed IPs.

## 1.2.187

### Hard reseller API keys from the start
- **Every reseller key is 40 random characters** (lower case, upper case and digits, each equally likely), from the
  creation of the reseller. The XC VM import no longer keeps the reseller's XC VM key (often 32 hexadecimal
  characters): each imported reseller gets a random key.
- **Simple keys already kept from XC VM are replaced once** when the panel starts with 1.2.187 (keys made of
  hexadecimal characters only, or shorter than 40): give the reseller's site or scripts the new key from My account
  or Resellers > Edit > API key. Keys made by NexPanel, and keys the admin types later, are not touched.

### Player API: movie and series fields like XUI / XC VM
- **`get_vod_streams` gives each movie its `plot`** (the panel's text, so the language chosen for TMDB, e.g. French),
  `cast`, `director`, `genre`, `release_date`, `youtube_trailer`, `episode_run_time` and `tmdb`, like XUI: apps that
  read the synopsis from the list no longer fall back to TMDB's English one.
- Also as in XC VM: `get_series` has `stream_type` and `release_date`; `get_series_info` has `release_date` and
  `last_modified`; each episode has `subtitles` and its `info` has `release_date`, `cover_big` and `subtitles`;
  `get_vod_info` has `release_date`, `kinopoisk_url` (the TMDB page), `rating_count_kinopoisk` and always `subtitles`.

### Fixes
- **Searching a channel, a movie or a series at the providers searches every provider** (backup source, provider
  channel of the name / logo sync, Add movie / series from a provider), the disabled ones too: providers imported from
  XC VM start disabled, so the search answered "No provider". The providers are read at the same time (faster with
  several), and when nothing is found the providers that could not be read are named with the reason.

## 1.2.186

### Country lock like XC VM
- **Forced country per line** (Lines > Edit, Mass edit, the lines list shows it): viewers from another country are
  refused; Off = the line follows Settings > Security > Allowed countries. ISP lock is unchanged.
- **Override country with first connection** (Settings > Security): a line with 1 connection and no forced country
  gets the country of its first connection, then other countries are refused. Quick tools > "Remove every country
  lock" resets them all (the next connection locks them again).
- **Forced country per package**: it wins over the line's choice, for the admin and for resellers.
- **Reseller permission "Can set forced country"** (member groups): the reseller chooses the country of a line when
  its package does not set one.
- Load balancers apply it themselves too. The XC VM import brings each line's forced country.

### Resellers: My account, their API key and a quick trial
- **My account** (reseller menu and top bar): the reseller's own API key (hidden until Show, Copy), the Trial API and
  Line API addresses, a **New key** button (the old key stops working at once), and optional **allowed IPs** (one IP
  or range per line; empty = the key works from any IP). Changing the password moved here from the dashboard.
- **The reseller API is on**: every reseller has a key (those without one get one), usable from anywhere by default.
  The admin can still turn the API off for one reseller (Resellers > Edit > API key) and see or set its allowed IPs;
  a reseller cannot turn it back on.
- **Generate trial** (dashboard and My Lines): a small window with the trial package already chosen (a list only when
  the group has several), username and password made for you and an optional note (e.g. the customer's email), then
  one click or Enter. It shows the trials used and says when the limit is reached.

### Fixes
- Member group notices imported from XC VM no longer show HTML code to resellers (`&lt;p&gt;...`): they are turned
  into plain text, for the notices already imported too.

## 1.2.185

### SSL certificates in Edit server
- **The certificate is managed in Servers > Edit server > SSL certificate** (main server and load balancers): Enable SSL,
  the free sslip.io address or your own domain, Verify and Get certificate. The server card only shows the certificate:
  HTTPS active / HTTP only / failed, the HTTPS address, the expiry date and when it renews, with a Manage button.
- **Certificates renew by themselves 30 days before they expire.** Main server: the panel reads the real expiry date of
  each certificate every 6 hours and renews it itself, on top of the daily renewal timer. Load balancers: their engine
  renews theirs. The card warns when a renewal is late (port 80 must reach the server).

### Modules install their libraries
- **The libraries a module needs are installed with it**, after you confirm the install or the update and before its
  program starts: Python libraries from its `requirements.txt` (in its own `.venv`, used by its program), Node.js
  libraries from its `package.json` (in its own `node_modules`), and system packages listed in module.json
  (`"requires": {"packages": [...]}`, apt, as administrator). What they need is added by itself: python3-venv, npm,
  the program's interpreter.
- **The safety check lists them before you confirm**: the system packages (those already installed are marked), the
  Python and Node.js libraries, and a point to check for system packages and for libraries taken from outside PyPI or
  the npm registry. System packages that would change the network, the firewall or the boot are refused, nothing is
  removed, and new services are not started during the install.
- **A library that fails does not stop the install**: the module row shows "Libraries failed" with the reason (the
  whole output is in the program log), and "Install again" retries them.

### Domains for playlists, and a certificate per domain
- **Edit server > Domains & IPs > "Offered for playlists"**: tick the domains you want to choose from when you give a
  line's playlist (the first domain is always offered). Lines > Playlist now opens a picker: the domain (and the
  reseller's domain), HTTP or HTTPS, then copy or download the M3U link.
- **Get certificate on each domain of the main server**: a free Let's Encrypt certificate of its own (port 80 must reach
  the server, directly or through a proxied record). The engine serves each domain its certificate by name, next to the
  server's certificate, and all of them renew 30 days ahead. The domain shows its state (requesting, valid until,
  failed with the reason, or covered by the server's certificate), the main card counts them, and a domain removed from
  the list takes its certificate with it. Playlists offer HTTPS on a domain once it has a certificate and SSL is on.
- **A load balancer with no domain listed shows the name of its SSL certificate** (its sslip.io address or its domain)
  in Domains & IPs and on its card, instead of "No domain": HTTPS viewers are sent to that name, HTTP viewers keep its
  IP. "Add to the list" makes it its first domain, for every viewer.

## 1.2.184

### Domains in Edit server (like XC VM)
- **The domains move from Settings to Servers > Edit server > Domains & IPs**, like XC VM: add a domain or IP, order
  the list with the arrows, remove one, then Save. Your current domains are carried over, the old default first.
- **Main server: the first domain goes in playlists and apps.** An app connected on another domain of the list keeps
  that domain; with no domain, links keep the address the app connected with. Domain & SSL > "Use this domain in
  playlists and apps" now puts that domain first in the list.
- **Each load balancer has its own list: its viewers are sent to the first domain** instead of its IP (`lb1.example.com`
  = that load balancer's ports, or a full address such as `https://lb1.example.com` when Cloudflare or a reverse proxy
  is in front; a full https address is used for HTTP and HTTPS viewers). No domain: viewers are sent to its IP as before.
- A domain can belong to one server only. Each one still gets an indicative check (in the background after Save, or
  with the refresh button) and is kept whatever the answer. The first domain shows on each server card.

### Live Streams: the channel's guide in one click (like XC VM)
- The EPG column shows a dot: **green** = the guide has programmes for the channel, **orange** = linked to a guide that
  has nothing for it, **grey** = no guide. Click a green dot to see the channel's **next 10 programmes** (time, title,
  description, the one on now highlighted): the same guide the apps get (same source and language).

### Nothing in playlists and guides names the panel
- The M3U header and the XMLTV guide no longer carry "Powered by NexPanel" or the project link: the files viewers
  download do not say which panel made them (`#EXTM3U url-tvg=... x-tvg-url=...` and a plain `<tv>`).

### Servers: redesigned cards
- Main server, load balancer and VPS proxy cards rebuilt: a coloured edge shows the state (online, offline, waiting,
  installing, failed), the role is labelled, and each figure is a tile with a gauge (CPU, RAM, engine RAM, viewers
  against the limit) that turns amber at 70 % and red past 90 %.
- Domain & SSL fits on one line (HTTPS active / HTTP only / failed, the address and the expiry date) and opens on a
  click, or by itself while a certificate request runs or after it failed.
- Actions grouped in a bar at the bottom of each card, with Remove set apart; a clearer empty state with an
  "Add load balancer" button.

### Renew a line
- **Renewing with another package keeps the line's bouquets that are in the new package** (in the line's order); a
  line that has none of them gets the package's bouquets. Same for resellers, Mass edit > Renew with a package and the
  Xtream API renew.

## 1.2.183

### Domains (like XC VM)
- **Settings > Playlists & API > Domains: add as many domains as you want**, pointed to the server, behind Cloudflare
  or behind a reverse proxy. Nothing has to resolve to the server: each domain gets an indicative check only (reaches
  this server, through Cloudflare, through a proxy, port closed, no DNS record yet), and it is saved whatever the answer.
- One domain is the **default**: it goes in playlists and apps (it replaces the old "Public host" field, which is
  carried over). An app connected on another listed domain keeps that domain in everything it gets back (player API,
  M3U, EPG, MAG, Enigma2), so a customer given a Cloudflare domain is never sent to another one.
- A domain is written `tv.example.com` (this server's ports) or as a full address (`https://tv.example.com`,
  `http://tv.example.com:8080`) when a proxy in front uses other ports.
- Lines > Copy M3U link: with several domains, the link of the line is offered on each one (its reseller's domain and
  the default first).

### Reseller domains
- The admin assigns a reseller its own domain (Resellers > Edit > Their own domain): pick one of your domains or type
  theirs, with the same check. Their lines' links and apps use it, including when the app connects on it (the M3U and
  the player API now keep the reseller's domain instead of the panel's). Sub-resellers keep the panel's default domain.

### Load balancers
- **Install a load balancer or proxy with a one-line command** (Servers > Add > One-line command), for VMs whose root
  password login is off (most cloud images) or when you only have a sudo user. Paste the command on the new server: it
  adds the panel's public SSH key to root (allowing root key login if it was turned off), then calls the main server,
  which installs the engine over SSH as usual and streams the install log back into the terminal. The command carries
  no password or secret, works for 30 minutes until the server is online, and can be regenerated for a reinstall.
- Clearer SSH errors when an install cannot log in (wrong password or password login off, with the way out).

## 1.2.182

### Core protection
- **Removed the last open-code path that let the panel run without the closed core.** The panel used to fall back to
  the plaintext `NP_INTERNAL_KEY` from the environment when the core did not answer (leftover migration code from the
  versions before the core). It no longer does: the internal key is revealed **only** by the core (`np_core`). The
  core still imports the key from the environment once at first boot and seals it, so fresh installs keep working; but
  a panel with no working core now has no key and cannot drive the engine. There is nothing left in the open code to
  bypass or emulate the core with an environment key.
- No other leftover old-version copies were found in the repository. The streaming engine still accepts its key from
  the environment on load-balancer nodes, which have no core by design and must keep it.

## 1.2.181

### Attribution
- **The "Powered by NexPanel" notice now also rides on the files your clients download**, not only the admin page.
  Every exported playlist (M3U) carries it on the `#EXTM3U` header (`x-powered-by="..."`) plus a comment line, and
  every EPG (XMLTV) carries it in an opening comment and in the standard `generator-info-name` / `generator-info-url`
  attributes next to your service name. Players ignore these lines and attributes, so nothing changes for viewers.
- The notice text and links are produced by the compiled core, so an open-source deployment cannot silently rebrand
  the generated playlist/EPG without replacing the core. The AGPL-3.0 §7(b) term (file `NOTICE`) still requires the
  notice to be preserved. Streaming and the API are never gated by this.

## 1.2.180

### DASH
- **A DASH source given as a script (`meg.php?id_stream=57`) that redirects to a manifest with a short-lived token no
  longer drops every minute or so** ("source 1 dropped after 1m26s (manifest: HTTP 401)"). The engine kept the
  redirected address as the source itself, so once its token expired it could only ask that dead address again. The
  source now stays the script: the manifest is asked where it redirected while that works, then the script again for
  a fresh address and token, without restarting the channel. Reported by a user, with the fix.
- **An MPD giving its next address (`<Location>`) is refreshed there**, like dash.js, Shaka and ExoPlayer; if that
  address refuses, the source's own address is asked again.

### HLS
- **Short-lived tokens no longer freeze HLS channels every time they expire.** A master playlist (or a script that
  redirects to one) was read once: when the token of the quality played expired, its playlist answered 401 / 403 and
  the channel froze until the stall timeout, then reconnected. The master, or the script, is now asked again at once
  for a fresh address, without a cut. Same for a script redirecting straight to a media playlist.
- **Separate sound renditions no longer go silent for good** when their token expires before the video's: the sound
  gets a fresh address from the master. If it still does not come back, the source is treated as down (failover to
  the backup) instead of playing without sound.
- **fMP4 channels whose init segment address changes** (a token per refresh, or two addresses taking turns like an ad
  break) no longer restart their muxer each time (continuity kept) nor drop when an earlier address comes back.
  Encryption keys and init segments with rotating addresses no longer pile up in memory on 24/7 channels.

### Sources
- **Session cookies of the provider are kept and sent back**, like VLC, FFmpeg and the IPTV apps do (a CDN giving
  its token as a cookie with the playlist refused the next requests with 403). Each channel has its own cookies; a
  `Cookie` header set on the channel is still sent.

## 1.2.179

### Categories
- **Order of the channels inside a live category** (like XC VM / XUI): Categories > Live > edit a category >
  Channel order lists its channels as your clients get them. Drag them or use the arrows (one step, to the top, to the
  bottom), sort A → Z, find one by name, then Save: apps (player API), playlists (M3U), MAG and Enigma2 show them in
  this order. A channel added to the category later, or moved into it, goes at its end. The order of the categories
  themselves stays in Category order (the button above the list, renamed from Reorder).
- Used with Settings > Playlists & API > "Channel order in apps" = "Category order, then channel order" (the
  default); with the bouquet order, the editor says so.

## 1.2.178

### Load balancers
- **A channel edited while a load balancer could not be reached is updated on it without restarting its engine**:
  the panel tells each server once to reload an edited channel; a load balancer that was reconnecting (or paused)
  missed it and kept playing the old settings until its engine restarted. It now compares what it plays with its
  local copy of the channels (updated live, and in full after a reconnect): 15 s after a change, a channel that still
  plays old settings is reloaded from the panel. It restarts only if its source settings changed (sources, proxy,
  user agent, headers, server tree, keys, tracks), is stopped if it was disabled, removed from this server or deleted,
  and the channel log says "settings changed while this server could not be reached". An edit saved with "Restart on
  edit" off that reached the server is not restarted by this check.

### Live streams
- **"backup" badge**: a channel playing one of its backup sources shows "backup · 12m 5s" next to its source, with
  the servers concerned when it plays on several (hover: source and time on each server). Its details show "On a
  backup for" and, in Servers, "backup 2 · 12m" on each server playing a backup. The badge goes away when the
  channel is back on source 1.

### Lines
- **The expiry shows the hour too** (like XC VM / XUI): "Mar 15, 2027 14:30" in Lines, MAG / Enigma2 devices, Mass
  edit and the renewal window, in the browser's time. The line editor already set the hour.

## 1.2.177

### Live connections
- **A viewer kicked after "Disconnect viewers after (hours)" starts again at 0**: the engine did close the
  connections after 8 h (restreamers excepted, like XC VM / XUI), but the app reconnected at once with the same
  connection and Live connections kept its old start (9-10 h shown). The start the server tells is now used.

### Live streams
- **RAM and CPU of each channel** in its details (like XC VM per stream), and per server in the Servers box:
  - RAM: total, and for DASH / ClearKey channels what the engine holds to read the source (segments, decrypt) then
    the MPEG-TS and HLS sent to the viewers;
  - CPU in % of one core over the last 5 s: reading the source (DASH: decrypt + remux) / making what viewers get.

### Backup sources
- **Stay on the backup while viewers watch** (Settings > Streaming, on by default): when source 1 works again while
  a backup plays, the channel stays on the backup as long as someone watches it (MPEG-TS, HLS, or a server relaying
  it), so the viewers get no switch; once nobody watches, it goes back to source 1 within a few seconds. A dead
  source 1 is never taken as back (an empty page or an error is not video). Off: back to source 1 as soon as it works.
- **A load balancer relaying the channel counts only if someone watches there**: the LB tells the server it pulls
  the channel from whether it has viewers (at once when it changes, then every 10 s). A 24/7 relay nobody watches no
  longer holds the channel on its backup; an LB with viewers does. An LB on an older version counts as watching.

## 1.2.176

### Channels whose sources are dead
- Checked on LB10: about ten 24/7 "FR :" channels (TRACE, RMC STORY, L'EQUIPE, BFM BUSINESS...) have only dead
  sources: one provider answers HTTP 404, the other an empty page (HTTP 200, no video). The engine asked them again
  every few seconds for ever and logged each switch: about 30 000 alerts a day.
- **An empty answer is now a refusal** ("answered without any video (channel offline at the provider)"), like a 404:
  the next source is tried at once instead of 3 times the same one, and the channel shows as gone at the provider.
- **A down channel is asked less and less often**: once every source failed, 2 s, 4 s, 8 s... up to every 2 minutes
  (unless "Retry a down channel every" is set in Settings). A viewer arriving still makes a new attempt at once, so
  the channel plays as soon as a source works again.
- **One alert instead of thousands**: "every source failed (last: ...)" is logged once; the switches of the next
  rounds are no longer logged.

## 1.2.175

### Installer
- **The installer never stops silently any more**: if a step fails, it says which step, the line and the command,
  and that running it again continues where it stopped (keeps what is done). Two steps that could end it without
  a word are fixed (adding the engine to the video / render groups for GPU transcoding, enabling the services).
- **The login is shown until someone signs in**: running the installer again after an installation that stopped
  now prints the panel address, the login and the password too.
- **On a VM or behind a router** the installer also prints the panel's address on the local network.
- **Backup reader 60x faster to install**: MariaDB (used to open XC_VM / XUI backup files) comes from MariaDB's fast
  mirrors (about 20 s instead of up to 20 minutes from archive.mariadb.org), checked against its SHA-256.
- New `install-test` workflow: a fresh install on clean Ubuntu 22.04 and 24.04 VMs (Actions tab).

### Support NexPanel
- Donations: [nowpayments.io/donation/Nexpanel](https://nowpayments.io/donation/Nexpanel) (crypto), also from the
  repository's **Sponsor** button and at the bottom of every release.

## 1.2.174

### Watch folders (checked on a real 108 000 file Sonarr / Radarr library)
- **Episodes named by their number only are added**, placed like Sonarr does with the show's TVDB numbering
  (the "[tvdbid-N]" of the folder): "One.Piece.E1106", "Beyblade.X.E082", "Leadale - 03 MULTI", "Twin Peaks - 20"
  (absolute number: season 2 episode 12), "The Order (2019) x 01", "02 Préretraite" in a "Season 3" folder. Also read:
  "The.Offer.S01.Ep01", "S03-E05" and seasons named by year ("Season 2026" / "S2026E19", "S2009E01"). They were left
  as "No season / episode number" (184 files on our server).
- **A file dated in the future** (a copy kept a wrong date, e.g. 2098) is no longer shown "Still being copied" for
  ever: it is added.
- **No more episode / movie taken by a file of another folder**: when TMDB gives two folders the same show (e.g. a
  show and its spin-off), a bigger file of the other folder replaced the episode (wrong episode played). A bigger file
  still replaces in the same folder (Sonarr / Radarr upgrade); from another folder it is now listed "Already in the
  panel (its file is in another folder)".
- **A file NexPanel may not read** (owner-only permission) says so: "The server cannot open this file: no read
  permission..." instead of "Not a readable video file", and is added at the next scan once readable.
- Results of files that are gone (renamed or replaced by Sonarr while copying) are cleared instead of staying
  "Still being copied" for ever.
- Episode names with a long season / episode number are no longer cut (players showed "S20E10" for S2026E105).

## 1.2.173

### Live connections
- **A viewer keeps its connection time through an update**: when the main server's panel was updated (or a load
  balancer's link to it dropped for a moment), every viewer the load balancer had told the panel about started again
  at 0 s in Live connections while it never stopped playing. The connection time is now kept:
  - a load balancer tells the panel when each viewer connected, and that time moves with the viewer to the new
    engine on a no-cut engine update (also for viewers taken over from an older engine);
  - the panel keeps the earliest known start of a connection it is told about again, with or without Valkey.

## 1.2.172

### Live channels
- **The speed is always shown for a playing channel** (seen on LB10):
  - HLS sources (one 6-10 s segment at a time, e.g. ICI Radio-Canada) lost their speed for 10-20 s each time a segment
    came a little late, then showed a wrong figure (1.6x) for a while. The speed is now kept through such a pause and
    measured since the connection like XC VM's, and an HLS channel stays "online" between two of its segments (up to
    twice its segment duration) instead of blinking "connecting" with its uptime at 0.
  - Sources sending much faster than real time (two FR channels at 10-13x) never showed a speed: their timestamps were
    taken for clock jumps. Up to 30x is now measured and shown (amber above 1.5x: the source sends faster than real
    time, players may skip).
  - The first seconds of a connection (the buffer a source sends at once) are left out, so a new connection does not
    show a catch-up for long; the speed shows about 20 s after the channel connects.
- **A DASH / ClearKey channel recovering no longer shows "connecting"** while its viewers are still fed:
  - when it reconnects to its source (a new connection, its manifest asked again, the wait before the next attempt),
    its viewers keep the last picture with silence, as while it waits for a late segment, instead of nothing, and the
    programme goes on where it stopped; at most the stall timeout, so a channel really down still goes quiet;
  - it stays "online" as long as its viewers have picture: the output goes out a prebuffer ahead, so a late segment
    on a new tunnel no longer makes it blink "connecting".

### Servers
- **SSH failures say what to fix**: an update, a server tool or a firewall change that cannot reach a server over SSH
  now tells why and what to do instead of "SSH: timeout": no answer within 15 s (a firewall drops SSH from the main
  server: allow the main server's IP on that port), connection refused (SSH not listening on that port), server
  unreachable, or the main server's SSH key refused (install the server again with its root password to add it back).

## 1.2.171

### Channel editor > Sources
- **One box per source, like XC VM**: each source has its own box, numbered in the order the engine tries them. Drag a
  source by its handle, or use its up / down arrows (handy on a phone), to change the order; add or remove a source in
  one click.
- **Test results stay under each source**: "Test all" reads every source for a few seconds (3 at a time) and shows the
  result under its box: works / fails, type, video, audio, bitrate, first data, or the error; the full details on a
  click. For a saved channel the last test of each source is kept and shown again (with when it was tested) the next
  time the editor opens; a result follows its source when it moves and is hidden when its address is changed.

### Engine
- **Network trouble no longer makes a DASH segment "refused"**: a segment whose downloads kept failing on timeouts or
  resets for 10 s was given up as refused by the source and skipped (a few seconds of picture lost after a proxy or
  tunnel hiccup). Only real refusals (HTTP errors) are given up now; network trouble is asked again and waited for.
- **Asked again every second while the picture waits**: a segment a player waits for is asked again about every second
  on network trouble (at once when a player starts waiting), not at the end of a longer backoff, like a rebuffering
  player.

## 1.2.170

### Live channels
- **Bitrate no longer drops to 0 kb/s on a connected channel**: a source sending HLS segments (6-10 s at once, e.g. the
  ICI Radio-Canada channels) showed 0 kb/s one moment and twice its bitrate the next, because the bitrate was the data
  received in the last 5 seconds. It is now measured over the picture time received (bytes / seconds of video), steady
  at every refresh; a channel receiving nothing for 20 s shows 0. The channel memory sized on the bitrate gets the right
  figure too.
- **A channel on several servers** shows the bitrate, uptime and source of a server where it plays, not of the first
  one listed when that one is not connected.

## 1.2.169

### Channel editor > Sources
- **Test every source**: with several sources, the source test reads each one on its own (3 at a time) and lists them:
  works / fails, type, video, audio, bitrate, first data, the error of a failing one, the full details on a click.
- **Add a backup source from your providers**: search the channel at your providers (name or ID, or "This channel" for
  its name) and add it to the sources in one click; it goes through the channel's proxy like its other sources, or
  direct when the channel has none.

### Engine: connections as stable as open source players
- **One connection per channel**: each channel now pulls on its own connections, like a player or one ffmpeg per
  channel (ffmpeg, Streamlink, players). Before, every channel of a proxy shared one HTTP/2 connection to the source:
  one lost packet or a slow tunnel slowed all of them at once. A stopped channel closes its connections. The new tunnel
  opened when the buffer empties (1.2.168) now concerns only that channel.
- **Manifest retried sooner**: a DASH manifest refresh that fails is asked again a second later (3 times, like
  dash.js), then at its usual pace.
- **Connection trouble is waited out, not skipped**: seen on LB10 after 1.2.168 (TVA Sports 1, a few minutes): a
  segment whose downloads had failed twice on network trouble (timeouts, resets) was still given up as if the source
  refused it. Now only a real answer of the source (HTTP error, missing key) makes it skip; a timeout or a reset is
  asked again on a fresh download while the viewers keep the picture, like a player rebuffering.


## 1.2.168

### DASH live: a stall or a reconnect no longer eats the margin to live
- Like players (ExoPlayer, Shaka, dash.js, hls.js), a reconnect goes on **from the segment after the last one sent**,
  even when the first segments come late (init included): it is no longer taken for a cold start that jumped to the
  next period, a few seconds from the live edge. That is how Telus channels ended at the live edge for good (margin
  2 s, a skipped segment at every ad break).
- A segment late at its time is **waited for** (the viewers rebuffer) instead of being given up and the clock caught up
  by racing through the programme: nothing of the programme is skipped any more because it was late, only a segment
  really missing (404 after the retries) leaves a hole, and that hole goes by in real time.
- While the output waits, the viewers keep the **last picture with silence** (one frame a second): players keep their
  connection. For a stall timeout at most: a channel really down goes quiet so players and panels relaying it see it.
- A channel that ran dry with less margin than its delay **rebuilds it** (picture held up to 30 s, then the programme
  goes on where it stopped): the channels left at the live edge by older versions heal at their next hiccup. The
  margin a channel may gain through outages is capped (delay + max(delay, 30 s)): past it, the next stall goes on
  near live.
- **New tunnel when the buffer empties**: when the Buffer Health Manager sees the ready buffer emptying while downloads
  are in progress (state WARNING or worse, filling below 0.9x), new requests to the source take a fresh connection
  through the channel's proxy while the old one finishes what it carries (make before break, nothing cut); the old
  connections close once idle. At most once every 45 s per proxy (the channels of a proxy share the renewal).
- Channel stats: `rebuffered` (output ran dry and went on where it stopped), `renewed` (new tunnels opened).

### Backup sources
- A source that **stalls** (no data for the stall timeout) or drops again within a minute now counts as a failed
  attempt: after the reconnect attempts it gives way to the backup sources instead of being asked again forever.
- The **offline clip** is marked (`X-Np-Status` header): another NexPanel pulling the channel as its source takes it as
  a failed source and goes to its backup sources at once (before, it relayed the clip as if the channel played, for up
  to 10 minutes). **Restreamer lines** get a plain 503 instead of the clip, so any panel (XUI, XC) moves to its backup.
- The check that the primary source is back no longer takes a status clip for a working source.


## 1.2.167

### Transcode (beta) — logo library and GPU (prepared)
- **Logo library**: in the Transcode tab, **Add a logo on the picture** > **From the library**: upload a logo once (PNG
  with transparency, JPEG or GIF, 4 MB at most) and pick it on any other channel; the same file is never stored twice.
  A logo can be deleted only when no channel uses it (the panel names the channels). **From an address** still works.
  Every server's engine fetches the library logo from the main server and checks its SHA-256.
- **GPU (beta, prepared, not yet tried on a real card)**: new **Hardware** choice per channel — Automatic (GPU when the
  server has one) or CPU only. On a server with an NVIDIA card (NVENC encoding, NVDEC decoding) or an Intel processor
  with Quick Sync (VA-API encoding), the engine tests each one at start on a short clip and uses only what gave correct
  pictures; anything else (and a GPU worker that stops) goes on with the CPU. The GPU is called from Go through the
  driver's own libraries (no ffmpeg) by a new file `bin/nexstream-gpu`, installed on the main server and pushed by the
  panel only to load balancers that have a GPU device. Output stays H.264.
- Servers page: new **GPU (transcode)** box per server (none on a server without a GPU). The live transcode state shows
  what encodes and decodes (CPU, NVIDIA NVENC / NVDEC, Intel Quick Sync).
- New `transcode_logos` table; `streams.overlay` gains `hw`, `logo_id`, `logo_sha`.


## 1.2.166

### Transcode in Go (beta) — per channel, from the stream editor
- New **Transcode (beta)** tab in the stream editor (live channels): **Transcode this channel in Go** decodes the H.264
  picture and encodes it again on the server playing the channel, entirely in Go inside the engine (no ffmpeg, no GPU).
  For each channel: **Resolution** (Automatic = Settings, as the source, or 1080p / 720p / 576p / 480p / 360p at most),
  **Quality / bitrate** (Economy, Normal, High) and **Frames per second** (as the source, 30 or 25 at most: halves the
  CPU of a 50/60 fps channel). **Add a logo on the picture** is now an option of the transcode (address, corner, height,
  opacity); a channel can be transcoded without a logo.
- Measured live on a 1080p 59.94 fps channel set to 720p / 30 fps at most: 30 fps, about 0.45 s of delay, about 6 cores.
- The CPU guards of 1.2.163 apply (Settings > Streaming > Transcode in Go: cores per channel, automatic resolution, CPU
  limit); when a server cannot keep up the channel plays as it comes and the transcode is tried again later.
- Channels set up with a logo in 1.2.163–1.2.165 keep it (seen as transcode on with a logo).


## 1.2.165

### Logo on the picture (beta) — HD channels
- A channel taller than **Logo picture height** (Settings > Streaming > Logo on the picture, 576 by default) is no longer
  refused: while it carries its logo it is made smaller to that height (1080p becomes 1024×576, or 1280×720 with 720),
  same frame rate and sound. Measured live on a 1080p 30 fps channel: 30 fps with about 0.5 s of delay, about 5 cores at
  576 and 6 at 720, so raise **CPU cores per channel** (2 by default) for HD channels; a channel that cannot keep up
  still plays without its logo. 1080 keeps the full picture (10+ cores).


## 1.2.164

### Release files
- The release archive now carries `LICENSE` and `NOTICE` (with the licences of the H.264 libraries compiled into the
  engine for the logo on the picture). The engine reports its version as 1.2.164 (it changed in 1.2.163).


## 1.2.163

### Logo on the picture (beta) — pure Go, no ffmpeg
- A live channel can now carry a logo drawn on its picture (stream editor > **Map** > Logo on the picture): image address
  (PNG with transparency, or "Use the channel logo"), corner, height and opacity. The server playing the channel decodes
  the H.264 picture, draws the logo and encodes it again, entirely in Go inside the engine (no ffmpeg, no GPU); the sound
  passes as it is, with its own timestamps. One process per channel, shared by all its viewers, in TS and HLS.
- CPU guards (Settings > Streaming > Logo on the picture): at most **2 cores** per channel at a low priority, pictures up
  to **576 lines** (SD; about 1 core for a 360p–480p channel), and logos stop when the server CPU reaches **85 %**. When
  a server falls behind or passes the limit, the channel keeps playing without its logo and the logo is tried again
  5 min later; a crash of the logo process cannot reach the streaming engine. The live state (fps, cores, delay) shows
  under the field. Relayed copies (server tree, engine update) already carry the logo and are not encoded twice.
- Applies without restarting the channel. While the logo is on, subtitle and teletext tracks are not sent.
- New `streams.overlay` column and three settings (`logo_max_cores`, `logo_max_height`, `logo_cpu_stop_pct`).


## 1.2.162

### Packages: choose which bouquets are pre-checked by default on new lines
- A package now has two bouquet lists: the bouquets it includes (as before) and, among them, the ones **pre-checked by
  default** when a line uses the package. On a new line — created by you or by a reseller — those default bouquets start
  checked; the package's other bouquets stay visible and can still be added. Leaving the default list empty keeps the
  previous behaviour (all of the package's bouquets are pre-checked). New `packages.default_bouquet_ids` column.


## 1.2.161

### Fix: a package could leave a line with no expiry (unlimited access)
- When editing a line, selecting the line's own package again (after trying another one) restored the line's stored
  expiry — and if that was empty, the line ended up with a package but "Never expires", i.e. unlimited access. A
  package now always implies an expiry: picking any package can no longer leave the expiry empty (it falls back to the
  package's duration from today). Creating a line was never affected; only one existing line was in this state and can
  be corrected by re-saving it with its package.


## 1.2.160

### Fix: column picker closed when scrolling inside it
- The "Columns" menu (show/hide columns, on every list) closed as soon as you scrolled inside it, especially on mobile,
  because a page-scroll listener also fired for the menu's own scroll. It now stays open while you scroll its list and
  only closes on an actual page scroll / outside tap. No other filter menu was affected.


## 1.2.159

### Line internet provider (ISP), recorded and shown — like XC VM
- Every line now records the internet provider (ISP) and network (ASN) detected from its connections, not only when
  "Lock to provider" is on. When you edit a line, the new **Internet provider** field shows the latest provider seen
  (e.g. "Bell Canada"), detected from the line's connections. New `lines.last_isp` / `lines.last_asn` columns; the
  value is refreshed on every connection and respects Settings > Logs > "Log viewers' internet provider".
- The former "Internet provider" toggle is relabelled **Lock to provider** (its behaviour is unchanged: lock the line
  to the provider of its first connection).


## 1.2.158

### Obfuscated core + sealing-seed rotation
- The closed core (`np_core.so`) is now **obfuscated**: the sealing seed no longer appears anywhere in the binary.
  It is reconstructed only at run time from a hashed table, so a static dump of the binary (`strings`/objdump) yields
  nothing usable. The binary is also hardened (hidden symbol visibility — only the NIF entry point is exported —,
  full strip, no unwind tables). This hardens **only** the compiled core; the Erlang/Go/React source stays open and
  editable exactly as before.
- **Sealing-seed rotation.** The at-rest seal of `NP_INTERNAL_KEY` (`/var/lib/nexpanel/np_core.sealed`) now uses a new
  seed. On first boot the core transparently reads a store sealed by an older core (<=1.2.157) and **re-seals it with
  the new seed** — no action needed, nothing is lost, and a server whose key is not in the env never loses it. Stream
  and relay tokens are unaffected (they depend on the internal key, not the seed): token bytes are unchanged.
- Fix: `np_util:internal_key/0` no longer raised `missing_env` during the brief startup window before the core has
  loaded the key (harmless but noisy crash reports from the stats collector on key-sealed servers).
- The previous non-obfuscated core (1.2.157) is withdrawn.


## 1.2.157

### Closed core — key sealing on the main server, and attribution kept in the core
- The native closed core (`np_core`) is back, now hardened and aligned with the XC_VM protection model. The panel
  serves no page and signs no stream without it (no change to the Xtream API, tokens or the wire — token bytes are
  identical to 1.2.152).
- **Internal key sealed in the core (main server).** On first boot the core imports `NP_INTERNAL_KEY` from the
  environment, seals it at rest (AES-256-GCM) in `/var/lib/nexpanel/np_core.sealed`, hands it to the local streaming
  engine over the loopback control channel, and then the plaintext `NP_INTERNAL_KEY` line is removed from
  `/etc/nexpanel/nexpanel.env`. The sealed store becomes the only copy of the key on the main server. Every panel
  path that needs the key (MAG handshake, cluster/relay auth, gateway Ed25519 tokens, control auth) now calls the
  core instead of reading the key from the environment. Load balancers are unchanged: each keeps its own key.
- **Attribution kept in the core (AGPL-3.0 §7(b)).** The "Powered by NexPanel" notice — bottom of every page, a link
  to the repository — is injected and verified by the core. Removing it locks the web interface reversibly (no data
  touched, streaming never interrupted); restoring it unlocks on the next load. See the new `NOTICE` file for the
  §7(b) additional term. Everything else — React UI, themes, images, menus, modules — stays open and editable.
- **Mobile fix:** the attribution line no longer covers buttons. Windows, the date-picker sheet and the side menu now
  reserve a strip at the bottom of the screen, so Save/Cancel and other controls stay fully tappable on phones.
- Safe update path: the updater runs an embedded-mode self-test of the core before switching, keeps the previous
  release for rollback, and restores the key from the sealed store if a core build had removed it from the env.


## 1.2.156

### Back to the 1.2.152 code — the closed core is removed
- NexPanel 1.2.156 is the **1.2.152 panel and engine, without the native core** added in 1.2.153. 1.2.153, 1.2.154
  and 1.2.155 are withdrawn. Panel pages, stream and relay tokens and the engine work exactly as in 1.2.152.
- Fix for servers on 1.2.153: every page answered `{"error":"internal_error"}` (HTTP 500); updating to 1.2.156 brings
  the panel back.
- `NP_INTERNAL_KEY` stays in `/etc/nexpanel/nexpanel.env`. If a core build had taken it out, the updater reads it back
  (same key) before replacing the panel; if it cannot, the update stops and the running panel keeps serving.
- Includes the NexPanel Classic UI 1.1.1 market entry. Engine unchanged (1.2.148).

## 1.2.152

### Fixes
- **Black screen after the 1.2.151 update on a panel renamed by replacing "NexPanel" in its files** (for example
  with `sed` on `/opt/nexpanel/web/assets`): the modules' interface (`window.NexPanel`) became invalid code and the
  panel did not open at all, not even in safe mode. Renaming the panel's files can no longer break it. The name shown
  to the users is the **Service name** setting.

## 1.2.151

### O11 API (O11 v4 / O11 Pro compatible)
- Scripts written for O11 now drive NexPanel channels: `POST /api/login {"Username", "Password"}` gives a token, sent
  as `Authorization: <token>` on `/api/stream/...`, `/api/provider/...` and `/api/server/...` (POST + JSON, as O11).
- A provider is a live category, a stream a channel of that category; add, list, read, edit (manifest, keys, start /
  end of an event...), delete, start, stop, restart. A channel added by an O11 script keeps its O11 id and its other
  O11 fields.
- Its own login and password (Show / Copy / Regenerate: the tokens given before stop at once), allowed callers and
  on / off on the **API page**.

### API page
- The **address of each API** to give to the scripts, with Copy: Trial API and Line API, XAccel (former routes
  `/xaapi` and Engine API v1 `/api/v1`), O11 (server address and `/api/login`).

### Modules: change the whole panel (module API 3)
- A module may now change **the whole panel** through `window.NexPanel.ui`: its frame (menu and header), **the menu**
  (add, hide, rename, reorder groups, pages and sub-menus), any page (replace, wrap, or add new pages), the columns and
  the form of any list, named places (header, top and bottom of every page, Dashboard), the look (style sheets) and
  the Live Streams Status cell (module.json `"panel_ui": {"script": "web/panel-ui.js"}`).
- **Turning a module off (or removing it) brings the panel back as before at once**, without reloading. A change that
  fails is left out: the panel's own frame, page or column shows.
- **Safe mode**: `/modules?np_safe=1` opens the panel without any module script in that tab, to turn a module off when
  the panel cannot be used.
- The safety check shows a module's panel script as a point to check.
- Modules stay after panel updates (they live in `/var/lib/nexpanel/modules`, apart from the panel's files).
- **Market**: **NexPanel Classic UI** (by Voxiatech): a top menu instead of the sidebar with flyout sub-menus, an
  accordion menu on phones, and the online time in the Live Streams Status column.

### Fixes
- XAccel API: in the first seconds after a panel restart, `/xaapi/stream/stats` could answer an error instead of
  "starting" for the channels of a server whose state was not known yet.

## 1.2.150

### API page (Access > API)
- **Its own page**, apart from Settings and Access Codes: the keys of the XC VM compatible APIs and the IPs allowed
  to call them, hidden with **Show**, **Copy** and **Regenerate** (asked first: the old key stops working at once).
  Only full administrators see it.
- **APIs on / off**: **Admin API**, **Reseller API** and **XAccel API** each have their own switch (asked before
  turning off). Off refuses every call of that API at once (`API_DISABLED` / `API disabled`); its keys, token and
  addresses are kept, on again works with the same keys.
- **Trial API & Line API**: the key of each administrator (with its own on / off), and the allowed callers (the
  servers of the cluster and the panel itself are always allowed).
- **Reseller API keys**: one random key per reseller, created with every new reseller (and sub-reseller), with Show /
  Copy / Regenerate and on / off. Keys are no longer sent in the reseller and administrator lists.
- **API addresses**: XC VM's Admin API / Reseller API access codes (`/CODE/trial_api`, `/CODE/line_api`) are listed
  here, no longer in Access Codes. They answer only for the keys of their kind and never open the panel; they can be
  turned off and on, never deleted.
- **XAccel stream API**: its token, allowed callers, changes applied or dry run, wait after a change.
- **XAccel Engine API v1** (`/api/v1/streams/...`, as documented by XAccel), next to the former routes
  (`/xaapi/stream/...`, unchanged for the current scripts), same token, IPs and on / off:
  - `GET /api/v1/streams`, `GET /api/v1/streams/stats`, `GET /api/v1/streams/{id}`, `GET /api/v1/streams/{id}/stats`,
    `GET /api/v1/streams/{id}/details`, `PATCH /api/v1/streams/{id}` (name, input URLs),
    `PATCH /api/v1/streams/{id}/dynamic-url` (list of URLs), `POST /api/v1/streams/{id}/start|stop|restart`;
  - answers `{"status": "success" | "error", "message", "data"}`; a stream by its XAccel ID or its name;
  - in the URLs, `decryption_key=` goes to the channel's ClearKey keys, `http_proxy=` to its source proxy (added
    once, empty = none) and `headers=` to its headers, on both forms;
  - the other XAccel endpoints (create, delete, users, servers...) answer "not available on NexPanel".
- **Fresh install**: a random key for the first administrator and a random XAccel token, different on every
  install. Nobody may call the XAccel API until its IPs are added.
- **Servers already installed**: the current keys, token and IPs are kept as they are (read once from
  `/etc/nexpanel/xc_api.json` and `xaapi.json`, then kept in the panel). Your site and scripts keep working.
- Keys and token changes go to the activity log without their values.

### Access codes
- **Access Codes**: an on / off switch in the list turns a code off without deleting it (asked first), and on again.

Engine unchanged (1.2.148).

## 1.2.149

- **Add created channel**: the content is now on the first tab (Details), right under the type, with a
  **Choose folders on the servers** button: pick the server, tick its folders, "Add N folders". It was hidden in the
  Sources tab behind the "Folders on the server" type. The Sources tab is no longer shown for created channels.
  Movies, series and files are still added below the button. Engine unchanged (1.2.148).

## 1.2.148

- **Live Streams > Speed**, like XC VM: how fast each channel plays compared with real time (ffmpeg's speed: media sent
  since the source connected / real time since then). 1.00x = real time (green), below 0.95x the source does not keep
  up (orange), below 0.80x (red), above 1.10x it catches up (blue). A channel on several servers shows its slowest
  server, each server in the tooltip; the column sorts with the slowest channels first. Also on Created Channels.
- Engine 1.2.148: the speed in the channel stats (`speed`).

## 1.2.147

- **DASH sources behind a load balancer (Telus)**: after a redirect the engine keeps asking the manifest where it was
  sent (DASH-IF IOP 3.2.15.3, like ExoPlayer, Shaka Player and FFmpeg) instead of the original address at every
  refresh. The load balancer sent each refresh to another CDN edge, which changed every segment address: segments
  already downloaded ahead were downloaded again (Telus channels pulled 2.2 times their bitrate through the proxies,
  up to 7 times on some). The redirected address stops answering: back to the original address at once.
- A segment or init segment is now known by its path, whatever CDN edge it comes from: nothing is downloaded twice
  when the edge changes, and a segment asked again goes to the newest address.
- Engine 1.2.147.

## 1.2.146

- **ClearKey / DASH channels stay on their own proxy**: retries and duplicate downloads of a late segment go through the
  channel's own proxy again, like 1.2.144 (no more switching to another proxy of the group). Settings > Streaming >
  *Proxy switching inside a proxy group* turns the 1.2.145 behaviour back on.
- **Streaming engine (NexStream phase 2)**, same defaults as before unless turned on in Settings > Streaming:
  - A ClearKey segment is decrypted once for the whole server and each HLS rendition is made once per segment, shared by
    every viewer (about half the work and a third less memory per segment); HLS segments are kept as long as players may
    still ask for them.
  - **Buffer health** per DASH channel in the stream stats (media ready ahead, segments in flight or missing, fill rate,
    Healthy / Good / Warning / Critical). *Measure and act* can pause a full read-ahead and rush the next segments.
  - **Live delay profiles**: Custom (your current delay and prebuffer, default), Stability 60 s, Balanced 36 s, Low 20 s,
    Auto per channel.
  - **Channel memory**: measured per channel and per server; optional RAM limit and smaller buffers for channels nobody
    watches.
- **Created channels**:
  - **Folders**: *Folders on the server* > *Choose folders* opens the servers' folders: tick several folders, on one or
    more servers. Each folder plays all its videos, sub folders included, in name order (Saison 2 before Saison 10),
    then the next item. Folders are read again at every loop: new episodes play, removed files are skipped. The form
    shows how many videos each folder has and their order.
  - **After an update or a restart** the channel goes on with the item that was playing (from its start), or the next
    one when it was nearly over, instead of item 1.
  - **MKV with laced AAC audio**: each audio frame gets its own timestamp (strict players stuttered on the repeated ones).
  - Length read from MP4 / MKV files, so *next in* shows from the first loop; their own **Created Channels** menu.
- **Live channels in several categories** (like XUI): the *Categories* field takes several (the first one is the main
  category); apps list the channel in each of them (player API, M3U, MAG, Enigma2) and bouquets following a category also take the channels that have it as an
  extra category.
- **Quick preview**: ClearKey DASH channels play in the browser (when the channel sends only E-AC-3 / AC-3, the preview
  takes the source's AAC track; apps are unchanged). *Copy link (VLC)* works on panels opened over plain `http://`
  and the link is shown to select it. On phones the preview opens above the menu.
- **Dates**: calendar picker with *+1 / +3 / +6 / +12 months* for line expiry and Mass Edit.
- Stream addresses answer browser players (CORS) on redirects too.

## 1.2.145

- **ClearKey slow segments, like dash.js / Shaka / ExoPlayer**:
  - **Init segments**: same retries and duplicates as a segment (20 s budget instead of 8 s then 2 s), kept across
    reconnects of the source, never cancelled by a segment that stops waiting for it (before, that segment's deadline
    was stored as the init's error and the next segments were skipped). Only a refusal twice in a row gives it up.
  - **Duplicates**: at most half more traffic per channel (was about 10 %), 64 at once per server (was 32), still one at
    a time per channel and never queued.
  - **Slow threshold learned per channel** (95th percentile of its last 64 downloads) instead of a fixed 0.75 x the
    segment; **retries with growing, jittered delays**; **segment memory capped** at 192 MB per channel and swept every
    5 s even when nothing new comes.
- **Phones**: tables scroll sideways and down again; the Actions column stays at the end of the row (it is pinned to
  the right only from 1024 px).

## 1.2.144

- **Provider name / logo sync (like XC VM)**: Edit stream > *Sync with provider*: the channel's name and/or logo follow
  the provider's channel (exact name, no prefix kept). The provider's channel is found from the stream's source, or chosen
  by hand. Checked every 15 minutes; each change is in the activity log (old and new value). Live channels only.
- **Created channels: whole folder**: *Browse* next to the playlist opens the server's files; *Add every video of this
  folder* adds each video of the folder, in name order (1, 2, 10).
- **Created channels: Now playing** (like XUI): under the channel's name, `5/30 · Movie name · next in 12 min`. The length
  comes from the movie / episode information, else from the first time the file played.
- **Quick preview** (like XUI): a Preview button on live streams, movies and episodes plays them in a small player inside
  the panel (HLS for live). The link is signed for that one item, valid 2 hours, and is not counted as a line connection.
  *Copy link* opens it in VLC when the browser cannot play the file (e.g. .ts, .avi).
- **Anti-block relays: no server to choose, they serve the stream to the viewer** (Proxies > Anti-block regions > *Add
  relay*: VPS, HTTPS address or SOCKS5 address). The viewer of a region stays connected to the relay, which fetches what he
  watches from the right server: live, movies, series, catch-up, module channels, and direct-source movies (they go through
  the servers for these viewers).
  - **VPS**: the panel installs its relay over SSH (no *Protects* to fill).
  - **VPS already installed**: *Add relay > VPS* lists the VPS proxies the panel already installed: choose one and its
    regions, nothing to reinstall (*Install on a new VPS* is still there).
  - **HTTPS proxy** (IP, port, user, password): tested from each load balancer when you add it, kept only if it can deliver
    to viewers (its port also takes incoming connections: SOCKS5 BIND with the same login, offered by many providers);
    a proxy that only opens outgoing connections is refused with what a viewer would get (e.g. 407). Relays added before
    (Nginx / CDN addresses) keep working: each is checked every 30 s towards every server and takes the viewers of the
    servers it reaches (a CDN pointed at the main reaches them all).
  - **SOCKS5**: through **BIND** (the proxy opens a port for each viewer, the stream comes back through it). Tested when you
    add it (refused with the reason when the proxy does not offer BIND), then every 2 minutes. Best for live .ts.
  - Existing relays keep working (their Nginx config forwarding everything to one server: they reach that server).
- **Gateways (phase 1): viewers never reach a load balancer's address.** The main server still authenticates and picks the
  server; it sends the viewer to a gateway (VPS proxy) with `/t/<token>`: a token **signed by the main only (Ed25519)** for
  that gateway, that server and that line, valid 6 hours. The gateway checks it (it cannot make one) and relays the stream
  (TS, HLS, DASH, Range, catch-up) to the server named in its routing table, never one given by the viewer.
  - **Gateway → load balancer over TLS 1.3, both certificates pinned** (the encrypted link; gateways now get their link
    certificate at install / update like load balancers). A load balancer only trusts a gateway's viewer address from its
    IP and, once it has a certificate, over TLS with it.
  - **Firewall on hidden load balancers**: with *Enable proxy* and a gateway for it, the load balancer's viewer ports accept
    only the cluster's addresses (main, load balancers, gateways); never on the main server.
  - **No address leaks**: redirects to another server of the cluster stay on the gateway, HLS playlists and DASH manifests
    are rewritten, server headers removed.
  - **Least loaded gateway**: of the next two gateways, the one with fewer viewers / less bandwidth for its limits (even split
    while equal).
- **SOCKS5 / HTTPS proxy relays are opened by the load balancer the viewer is sent to, never by the main**: tested from each
  load balancer when added and every 2 minutes; a load balancer uses them only if its own test passed; not used for the
  main's content. The viewer's address kept is the one the main saw (his real IP), not the one the proxy reports.
- A relay that reaches no server any more shows *offline* at once in Anti-block regions.
- **Live Connections: GeoIP**: the viewer's real IP with a small country badge (country name and internet provider on
  hover), an *All countries* filter (with *Unknown*), and the search also finds a country by code or name.
- **ClearKey channels: duplicate download back, safely** (Settings > Streaming > *Duplicate downloads on ClearKey channels*,
  turned on once by this update): a segment is asked a second time on another connection only when it risks coming too
  late (it plays soon and the download in progress will not make it, or nothing comes); a slow segment read ahead with
  time to spare, or a download about to end, is never asked twice. Bounded so it cannot pile up: one duplicate at a time
  per channel, about 10 % more traffic per channel at most, 32 at once per server, never queued, at most 8 connections to
  one source through one proxy. Fewer reconnects of ClearKey channels on slow proxies, without the 1.2.123 extra traffic.
- **Module market**: System > Modules lists community modules (first one: **OK Info Channel** by Mafy87), installed in one
  click through the usual safety check. When a creator publishes a new version, the panel shows it within 6 hours (was 24):
  in the module's row, in the market (*Update to vX.Y.Z*) and in the top bar (*1 module update*).

## 1.2.143

- **Anti-block regions (ISP blocks on match days)**, Proxies > *Anti-block regions*: a region is a list of countries
  (e.g. UK = `GB, IE`), an on/off switch and its proxies. When it is on, viewers whose country (GeoIP) is in it connect to
  one of its proxies, which connects them to the server (live, movies, series); viewers are shared out equally between
  its online proxies. Other countries go straight to the server. None of its proxies online: straight to the server.
  Several proxies per region, and a proxy can be in several regions. Viewers already watching are never cut.
- **Proxies of a region**: VPS proxies installed by the panel (they now reach every server; *Protects* is optional), and
  **HTTP(S) relays**: an address of yours (Nginx, Caddy, BunnyCDN, Gcore) that forwards to one server. The viewer's real
  address travels in a signed token; the panel checks each relay every 30 s.
- **A VPS proxy can go out through a SOCKS5 / HTTP proxy** (Edit proxy > *Goes out through*). SOCKS5 / HTTP proxies cannot
  take viewers directly: IPTV apps cannot be told to use them.
- **Force proxy on a line**: a customer blocked by his internet provider always goes through a proxy (his region's, else
  any), whatever his country. Admins, and resellers whose group has the new *Anti-block lines* permission. Also in Mass Edit.
- Quick Tools > *Anti-block regions*: turn every region on or off at once. *Enable proxy* on a server works as before.
- **Tables fit the screen on desktop** (1280 px and wider): no more horizontal scroll bar hiding the Edit buttons. A wide
  table gets tighter (less padding, text on two lines, sort arrows only on the sorted column) and keeps every column.
- **Columns button** on every table: tick the columns you want to see; the choice is kept in this browser.

## 1.2.142

### Lines: Note button (like XC VM)
- Lines (admin) and My Lines (resellers): a Note button on each row, in colour when the line has a note. It opens the note
  to read and change it without opening the line. Admins also see and edit the private admin note; resellers only the note
  of their own lines.

### Modules: more powers, kept across updates (module API 2)
- Act in the panel like an admin: `"permissions"` (pages of the admin groups, or `"*"`) lets the module's program use the
  admin API through the SDK (`/api/module_sdk/ID/panel/...`); any other page is refused, modules are never managed by a
  module, each action is in the activity log as `module:ID`.
- More events: `"events"` is now a list: `activity`, `stream`, `viewer` (start / stop), `line` (created, renewed, enabled,
  disabled, updated, deleted, expired), `content` (added), `server` (offline / online), `security` (ban / unban). Never a
  password. `"events": true` works as before.
- Accept or refuse a connection: `"hooks": {"connect": "/path"}` is asked before each new connection; no answer within
  400 ms, an error or a stopped module lets the viewer in.
- More places in the panel: Dashboard widgets, buttons on the rows of a list (also for the ticked rows), tabs in an edit
  window (`"ui"`); pages for resellers (`"reseller_menu"`).
- In the apps: a message per line (`lines.app_message`, Xtream `user_info.message`), a normal channel given by a module
  (`module-source://ID/path`), a guide given by a module (EPG `module://ID/path.xml`).
- `"requires": {"api": 2}` and `GET /api/module_sdk/ID/info`; everything is documented in examples/modules/README.md and
  kept working by later versions. The example module (Notes 1.3.0) shows every part.

### Modules: closed doors
- A reseller's request reaches a module's program only under `/reseller/...` (never its admin paths), and only for the
  modules that give pages to resellers; paths with `..`, `.` or encoded `/ . \` are refused.
- Every request from the panel says why it comes (`x-np-for`: user, cron, events, connect, source, epg).
- A module's answer is never run as a page of the panel (sandboxed, no type guessing).
- Only an admin with the Modules permission can take a channel or a guide from a module (an admin without it cannot read a
  module through a channel); the XC admin API cannot set a module as a source.
- Password settings of a module are never sent back to the browser (left empty = kept).
- The safety check lists the new powers before install (acting with every right is a serious risk).

### Fixes
- Resellers: creating a sub-reseller could fail now and then ("The database refused this request").

## 1.2.141

### Modules: a channel for each viewer
- A live channel whose source is `module://ID/path` is made by that module's program for each viewer: the engine of the
  main server checks the line as for any channel, then asks the program with the module's secret and who is watching
  (`x-np-viewer`: username, line id, channel id, IP; never the password), and streams its MPEG-TS answer to that viewer
  only. Load balancers send these viewers to the main server; `.m3u8` plays as `.ts`; the viewer holds one connection.
- Personal channels (account info, what's new...) no longer need a patched engine: they live in a module and keep working
  after every update. See examples/modules/README.md.
- `{username}`, `{line_id}` and `{channel_id}` in the source are replaced by the viewer's (`module://ID/stream?user={username}`).
  A module's own address with them (`http://127.0.0.1:PORT/stream?user={username}`, what such modules show) works the same.
- A module keeps its local port from one start / update to the next, so a channel pointing to it does not break.
- These channels never run on their own (always-on ignored): there is one stream per viewer.
- Streaming engine 1.2.141 (switched without cutting viewers on update).

### Lines: the package sets connections and expiry
- Lines > Add / Edit (admin): choosing a package fills Max connections and Expires at. New line: from today (package days,
  or its trial hours). Changed package on a line: added to the time left (from today when expired or unlimited). Going back to
  the line's own package restores its values. Both stay editable before saving.
- Resellers: a line always takes the connections and the expiry of its package (create, trial, renew); a reseller can never
  make a line unlimited. Only an administrator can.

## 1.2.140

### Modules: administrators only
- Installing, updating, turning on, settings, program log, Go back and uninstall: full administrators only (group with every
  right). The Modules right alone only opens the module pages; resellers and other admins get nothing (403).
- Installing, updating, turning a module on and Go back ask for the admin's password again (a session left open is not
  enough); wrong passwords are logged and slowed down. Nothing to run on the server: all from the panel.

### Security center: restreamers using XUI.one no longer banned
- A restreamer's XUI.one server probes its sources with `/probe/<base64 of the stream address>`; each call is a different
  missing page, so the "page scanning" rule banned the restreamer's IP every few minutes and cut its channels. These calls no
  longer count as a scan.
- The security log decoded nothing and showed the line's password inside that base64: it is now decoded and masked
  (`/probe/[/live/user/***/5258.ts]`), and the entries already logged are hidden on update.
- Streaming engine 1.2.140 (switched without cutting viewers on update).

## 1.2.139

### Modules: only through the panel
- No public module address any more: `/mod/...` answers 404 and `"public"` in module.json is ignored (shown in the report).
- A module's pages open only inside the panel: the panel gives the page a ticket for the logged-in admin (Modules permission),
  kept 4 h in a cookie limited to that module's files; without it, `/modules/ID/...` answers 401.
- The module SDK (`/api/module_sdk/...`) answers only the module's program on the server itself, never a call from the
  internet, even with the module's secret.
- A module whose program (or a process it starts) listens on anything but 127.0.0.1 / ::1 is stopped within seconds and turned
  off, with the reason in its status, its program log and the activity log. The check warns before install
  ("Listens on every address").
- Example module 1.2.0 (no public address). Modules page readable on phones (example card and module rows).

## 1.2.138

- Release checks: the example modules may hold only source files (code, pages, SQL, docs) and no outside address (only
  this repository, the local panel and placeholders such as YOUR-PANEL); the release stops otherwise. No change to the panel
  or the streaming engine.

## 1.2.137

- The example module ships complete: its SQL files (migrations, uninstall.sql) were missing from the 1.2.136 package and from
  the repository, so its tables were not created. The release build now stops if they are missing.

## 1.2.136

### Live streams: Online colour from the last hours
- **Online** turns yellow or orange with the restarts (or failed attempts) of the **last 3 hours** only: older restarts keep it
  green. Yellow from 2, orange from 5 by default; hours and levels in Settings > Streaming. The tooltip shows both counts.
- The Restarts column keeps its own window and the problem level.

### Example module for developers
- Ships with the panel: **System > Modules > Example module for developers** installs it (through the usual check) or
  downloads its `.zip`. Commented: own tables, menu page, settings (text and toggle), its own program, scheduled task,
  panel events, activity log, public address. Its README.md walks through each part.
- Public module addresses now reach the program with `x-np-public: 1`, so a program can tell anyone apart from the panel
  and the admins (the example only answers `/hello` there).

## 1.2.135

### Live streams: Online in colour
- The **Online** status turns yellow, then orange, with the channel's restarts (or failed connection attempts) over the
  restart window: green below half the problem level, yellow from half, orange at the level (Settings > Streaming,
  10 by default). Problem channels show at a glance, like the XC VM indicator. Click it for the restart details.
- The Restarts count uses the same colours. Streaming engine unchanged (no engine switch on update).

## 1.2.134

### Restart count of the live channels
- Live streams > **Restarts**: how many times each channel's source dropped and the engine reconnected (all servers),
  with its failed connection attempts, over the last hour, 24 hours or 7 days (each admin picks the window, kept in
  the browser). Sortable, red at the warning level, amber at half.
- Click the count: restarts, failed attempts and source switches per server, and the latest events.
- Filter **Problem channels (restarts)**: the channels at the warning level in the window.
- Settings > Streaming > Restart count: default window and warning level.

### Modules
- System > Modules, like XC VM, and a module can create its own tables: install from a `.zip` or a GitHub repository
  (latest release, updates offered), SQL migrations, pages in the menu, settings, its own program (started,
  restarted and logged by the panel), scheduled tasks, panel events, public address, uninstall with or without its data.
- Full database access, accepted by the admin at install. Documentation and a complete example in `examples/modules`.
- Safety check before every install and GitHub update: a report of what the module does (database changes, its own
  program, network, system files...). Serious risks need the module name typed and the responsibility box ticked.
  A copy of the database is made before its migrations, with **Go back** if something goes wrong.
- The creator's nickname (and link) declared in the module is shown. Guide: Go recommended for a module's program
  (one file, about 5 MB of memory, runs next to the panel, never inside it).

### Live streams
- Every column sorts, including viewers, uptime, bitrate, status and source from the engines.

### Dashboard
- Every tile opens its page: Active connections > Live connections, Streams online / down > Live streams filtered
  online / down, Live channels > Live streams, Active lines > Lines (active), Resellers, VOD library > Movies,
  Bandwidth / CPU / Memory > Servers. Only the pages the admin may open. Reseller home: Credits > Activity,
  Active lines, Expiring (now 14 days, like the Expiring soon filter).
- Streams down / online count only channels that still exist (same number as the filtered list).

### XUI.one / XC VM import: channel order
- The source's **Channel numbering** comes along (Settings > Channel order in apps): with XUI's default "bouquet", apps
  list the channels in the order set inside the bouquets, like before the migration (not by the old channel ID).
- Radio categories (numbered apart in XUI) come after the live categories instead of mixing with them (Radio was first).

### Deleting movies, series and episodes
- Removed from the panel and from the bouquets; the file is never deleted on the server (recordings included).
- A watch folder does not add a deleted item back: Results shows it as "Deleted in the panel" with **Add again**.
  Clear results keeps these.

## 1.2.133

### Menus like XC VM
- Each page of the menu opens its options, like the XC VM menus: Add / Manage / Import / Mass edit. Movies: Add movie,
  Import a folder, Import an M3U list, Manage movies, Mass edit movies. Series: Add series, Manage series, Add episode,
  Manage episodes, Import a folder, Import an M3U list, Mass edit series, Mass edit episodes. Also Live streams,
  Categories (with Category order), Bouquets, TV guide, Recordings, Watch folders, Providers, Lines, Resellers,
  Packages, MAG & Enigma2 (Add MAG, Add Enigma2), Groups, Administrators, Access codes, Servers (Add load balancer),
  Proxies, Blocks, Logs and Settings (each section).
- The menu of the current page stays open and shows where you are; the page name still opens the page.

### Episodes page (XC VM "Manage Episodes")
- Every episode of every series, with its series, servers, type and state; filters by series, server and state.
- Add episode from the menu: choose the series, then Details / Information / Advanced / Servers like Add movie (server
  file browser, provider, TMDB episode, server tree, subtitles, direct source).
- Pick a series at the top of the page to add a whole season or fill it from TMDB.

## 1.2.132

### Category order, like XC VM
- Categories > Reorder: drag the categories (or use the arrows) and save. Apps (player API), M3U / M3U+ playlists, MAG
  and Enigma2 list the categories in this order. One order per type (live, movies, series).

### TV guide reaches the apps
- The guide language of a channel is now a preference, like XC VM: the title in that language when the guide has it,
  else the one the guide has. Before, a channel whose guide had no programme in its language sent no guide at all.
  Applies to the player API (short and full EPG), XMLTV, MAG, Enigma2 and recordings.
- XMLTV is sent as `epg.xml`, and gzipped as `epg.xml.gz` with `xmltv.php?...&gzip=1`.

### M3U / M3U+ like XC VM / XUI
- XC VM addresses with the account in the path: `/playlist/USER/PASS[/m3u|m3u_plus]`, `/player_api/USER/PASS[/action]`,
  `/epg/USER/PASS` and `/epg/USER/PASS/gz` (also through the load balancers, also with a numeric password).
- M3U+: `x-tvg-url` next to `url-tvg`, `timeshift="days"` on channels with catch-up, no `tvg-id` on movies and episodes,
  episodes named `Show S01E01`.

### Movies and series
- Year in the names (Settings > Movies and series: "Add the year to movie and series names") in the player API, M3U,
  MAG and Enigma2; "Movies and series by year": newest year first.
- Adult content per category: "Adult content" in the category form (names with Adult, XXX, Porn or 18+ start ticked).
  MAG locks it behind the parental PIN, apps receive `is_adult = 1`. Imported from XC VM.
- Servers per title: a file keeps the server that holds it; the XC VM import reads the catch-up server of the channels.

### Engine
- `/epg`, `/playlist` and `/player_api` with the account in the path are never read as a `/USER/PASS/id` stream.
- Engine version 1.2.132.

## 1.2.131

### Add movie / Add series / Add episode, like XC VM / XUI
- Forms in tabs like XC VM: Details / Information / Advanced / Servers (movies and episodes), Details / Information
  (series).
- Server file browser: a "Server" button next to the source opens the folders of any server (main or load balancer);
  click a video to use it (the server holding it is set at the same time). Also for subtitle files (the language is taken
  from `Movie.fr.srt`), the folder of a whole season and the folder import. Hidden files are not shown, files already in
  the panel are marked.
- Pick from a provider: search a title in one or all of your providers (their list is kept 10 minutes) and click it.
  Movie: its link, container, title, poster, year and TMDB id are filled in. Series: its info is filled in and its
  episodes are added when the series is saved. Episode: choose the series, then the episode (link, season, number,
  title, plot, image).
- Categories in a single field: type to add one, or a new name to create it. The first one is the main category
  ("make main" to change it), the others are the extra categories.
- Import a whole folder (Movies and Series pages, XC VM "Import"): a folder of a server, with or without its sub folders,
  a category, bouquets, TMDB language, "Don't use TMDB" and "Skip the files not found on TMDB" (on by default; off, they
  are added with the file name). Runs as a one-time watch folder (TMDB / TVDB ids in the names, `.titles.json` and
  duplicates are handled the same way) and shows the result when it is done.

### Episodes
- TMDB per episode: "TMDB episodes of season N" lists the episodes of the series' season; a click fills in the number,
  title, plot, image, air date, rating and duration.
- Whole season: XC VM naming "Add the series name" / "Add the episode number" (`Show - S01E05 - Title`, the TMDB title
  when it is added), files and links already added (in any series) come unticked and are skipped.

### Servers per title (XC VM server tree)
- A movie or episode played from a link can be given several servers: each viewer is sent to the least loaded one that
  is up, like live channels (a line's forced server is honored). None ticked, or none up: the main server delivers it,
  as before. A file is always delivered by the server that holds it.
- Also in the M3U import and the whole season from links ("Delivered by").

### Engine
- `/ls`: one folder of the server (sub folders, video and subtitle files) for the file browser.
- Watch folder scan without the sub folders ("Scan the sub folders too" off).
- Engine version 1.2.131.

## 1.2.130

### Watch folders: TMDB / TVDB ids in the names, like XC VM
- A TMDB or TVDB id in the folder or file name (Radarr / Sonarr / Plex / Jellyfin names: `[tmdbid-603]`, `{tmdb-603}`,
  `tmdb-603`, `[tvdbid-81189]`, `{tvdb-81189}`) is used before any title search; the last id of the path wins (the
  file's own id before its folder's). A TVDB id is looked up on TMDB.
- Series TMDB does not have (a Sonarr `[tvdbid-N]` folder TMDB cannot match): built from TVDB (Sonarr's public metadata,
  no key needed) with the same ids as XC VM (900000000 + TVDB id), so series migrated from XC VM are found again.
  Episode titles TVDB leaves empty can be given in `<series folder>/.titles.json` (`{"S02E05": "Title"}`).
  Option per series folder ("TVDB", on by default).
- "Import once": the folder is scanned once, then switched off.

### Container detected automatically
- Movie and episode forms: container "Auto" (the default) is read from the file on its server, or from the first bytes
  of the link (its extension only when it cannot be read). The result shows as you type; changing the source of an
  existing movie or episode detects it again.
- A whole season and the M3U import use the real container too (links without an extension are read after the import).
  Watch folders already read the real container of every file.

### Adding movies and series
- M3U import (Movies and Series pages): from a URL or pasted, preview of the movies and episodes found (names with
  S01E02), live channels skipped, items already in the panel left unticked; categories from the list's groups (created
  when missing) or a chosen one, bouquets, TMDB info added in the background.
- A whole season at once (Episodes window): from a folder of a server (episode numbers read from the file names, editable)
  or from a list of links.
- New category and new bouquet right from the movie and series forms; the bouquets of a movie / series are chosen in its form.

### Mass edit
- 500 / 1000 / 3000 / 5000 rows per page (lists accept up to 5000 rows).
- Movies and series: other categories (add / remove / only these, with undo), direct source, TMDB language, and TMDB
  info (fill what is empty or replace) refreshed in the background.
- Episodes: move to another series and / or season (refused with a clear message when that episode number is already
  there), direct source.

### XC VM / XUI import
- Watch folders (movies and series: server, folder, categories, bouquets, fallbacks, language and options) and their
  genre to category map come along. A folder already watched here and a genre already mapped here are left as they are.
- The TMDB API key and language come along with the movies and series when NexPanel has none (backup files too).

### Engine
- The file check also reads links (first 64 KB); a series folder's `.titles.json` can be read by the panel.

## 1.2.129

### Movies, series and episodes: full TMDB info like XC VM / XUI
- TMDB now fills (and the apps now receive) the original title, backdrop, YouTube trailer, cast, director / creator,
  release date, country and age rating (of the language's country, else the US one), on top of title, plot, poster,
  year, rating, genre and duration. The apps' movie info also gets the genre and TMDB id that were sent empty before.
- TMDB language per movie / series (Info tab), used by the TMDB search, the Tools TMDB refresh and the episodes.
- Seasons are kept (name, summary, poster, air date) and sent to the apps; episodes get their image, rating and air
  date. Episodes window: "TMDB info" fills what is empty, "Replace from TMDB" replaces it.
- Several categories per movie / series ("Other categories"): listed in each of them in the apps, in the category
  filters and counts, and bouquets that follow a category take them in too. A deleted category leaves them.
- Direct source per movie / episode: the player is sent to the source address itself (no traffic through the servers,
  no connection counted), and the apps get it as direct_source, like XC VM.
- Movie form split into Details / Info / Advanced tabs; a full YouTube link pasted as trailer keeps its video key.
- Watch folders and the Tools TMDB actions write every field; a series also gets its seasons and episode info.

### XC VM / XUI import
- Movies, series and episodes keep all their info (original title, backdrop, trailer, cast, director, release date,
  country, age rating, seasons, episode image / rating / date), their extra categories, their TMDB language, their
  subtitles, direct source / direct proxy and their added date ("recently added" in the apps stays right).
- Files on an XC server ("s:4:/path", or a plain path served by that server) are linked to the same server here
  (matched by IP, then name, the XC main to the main server) and play without waiting for a watch folder.
- Columns missing in older XC / XUI versions are read as empty instead of failing.

### SSL
- A test of the main server's certificate no longer turns an active certificate's status into "ready to issue".
- Engine version 1.2.129.

## 1.2.128

### Main server domain behind Cloudflare, load balancer certificates on former XC VM servers
- The main server's domain can now be a proxied record (Cloudflare orange cloud): instead of requiring the domain to
  resolve to the main server's IP, the panel asks the domain for a one-time code over port 80 and accepts it when this
  panel answers (directly or through the proxy). A domain that does not reach the server is still refused, with a
  clearer message. Let's Encrypt validates through the proxy the same way.
- When the domain answers through Cloudflare, the "Cloudflare" setting is turned on by itself, so the viewers' real
  address is read from `CF-Connecting-IP` (trusted only from Cloudflare's own address ranges) instead of seeing
  Cloudflare's addresses for everyone (line IP limits, bans, countries).
- Load balancer certificates (sslip.io or own domain) failed with "does not point to this server (validation file
  not found, HTTP 404)" on servers that ran XC VM before: the engine wrote Let's Encrypt's validation file into XC VM's
  old certbot folder although the engine itself serves port 80 now. That folder is only used while XC VM's web
  server still owns port 80; otherwise the engine answers the validation itself.
- Engine version 1.2.128.

## 1.2.127

### XC VM compatible stream API (`/xaapi`): DRM sources and server statistics
- A script that sends a source with its ClearKey in the address (`?decryption_key=KID:KEY`, as XAccel and XC VM take it)
  now plays: the key goes to the channel's keys and the address is saved without it. Before, the address was saved as
  it came and the channel had no key, so a Prime Video or Sportsnet+ source sent by a script stayed encrypted. A new
  address without key (placeholder, relay, plain source) leaves the channel without key, like XAccel.
- While the panel has no fresh statistics from a server (no heartbeat for "Mark a server offline after", or the first
  seconds after a panel restart or update), the channels of that server show `starting` instead of `stopped`. Scripts
  that re-apply a `stopped` channel no longer restart every channel of that server (live games included) after a
  panel restart or a short loss of the link.
- Engine version 1.2.127 (no engine change).

## 1.2.126

### HLS sources with a separate audio playlist now have sound
- An HLS source whose master playlist puts the sound in its own playlist (`#EXT-X-MEDIA:TYPE=AUDIO` with a `URI`,
  video variants without audio, as some broadcasters and CDNs do) played without sound: only the video playlist was
  read. The engine now follows the audio playlist next to the video one and merges its packets into the video
  segments by timestamp, under a programme table (PMT) that lists both tracks, language included, like a player or
  ffmpeg reading the master playlist.
- The audio of the chosen quality's group is used: the default track first, never the audio description track when
  another exists. Plain and AES-128 audio segments are supported.
- The video waits for the audio of the same moment (a few seconds at most), so sound and picture stay in sync; if the
  audio playlist fails, the video keeps playing and the sound comes back when the audio playlist answers again.
- Nothing changes for sources whose video already carries sound, or for fMP4 HLS sources.
- Engine version 1.2.126.

## 1.2.125

### DASH: no more stale downloads piling up on a busy server
- A segment whose deadline passes while it waits for a download place is now dropped instead of being downloaded
  late. On a server with many DASH channels, hundreds of such downloads could pile up per channel and be fetched
  long after they were needed: up to 3 times the useful traffic, and the init segment of a channel that starts (or
  starts again) stuck behind them ("segment late (init: context deadline exceeded)", channel stays connecting).
- A segment waiting before its next try gives its place of the server back. Before, a failing segment kept one of
  the server's download places during its pauses, up to its deadline: on a busy server most places could be held by
  segments that were only waiting, and every channel waited behind them.
- Engine version 1.2.125 (1.2.124 changed the engine but still reported 1.2.121).

## 1.2.124

### ClearKey channels: one download per segment
- A ClearKey channel now downloads each segment once. Before, a segment slower than usual was asked a second time on
  another connection and the first answer won: up to twice the bandwidth, and every cancelled copy closed its
  connection (through an HTTP proxy, a new tunnel each time).
- New toggle **Settings > Source monitoring & reconnection > Duplicate downloads on ClearKey channels** (off by default)
  to bring the duplicate download back, with a note that it uses up to twice the bandwidth. Other channels keep it.
- A failed or stuck segment is still asked again until it is needed, like before.

### Installer
- A first install with `set -o pipefail` no longer stops on a server where `sysctl` does not expose a network key
  (containers, some VPS), where the Valkey binary cannot print its version, or before the release files are found.

## 1.2.123

### XC VM compatible APIs
- **Trial API** (`/trial_api`): create, list and delete trial lines, read the account's trial limits, with the same
  requests and answers as XC VM. Trial lines get the trial package's bouquets (without `RESTREAMER`), TS + HLS.
- **Line API** (`/line_api`): create and renew paid lines from a package of N months / N connections, find a line by
  username or by email, channel status of a category. Reseller keys pay the package credits.
- **XAccel-compatible stream API** (`/xaapi/stream/...`): channel state, source update, start / stop / restart and
  dynamic URL (refused while the channel plays unless forced), slot to channel map, local copy of another slot through the
  signed internal relay.
- API key per account (`users.api_key`), caller IP allowlists in `/etc/nexpanel/`. See
  [XC VM compatible APIs](docs/xc-compatible-apis.md).

### Fixes
- Installer: a first install with `set -o pipefail` could stop while detecting an existing Valkey service.

## 1.2.122

### Backups
- **Backups per day** (Backups page): 1, 2, 3, 4, 6, 8, 12 or 24 a day, spread evenly from the first hour (4 a day from
  04:00 = 04:00, 10:00, 16:00, 22:00). Before, the only setting was the hour of the single daily backup, so "4" meant
  "at 04:00". The page shows the exact times and about how many backups are kept. A panel restart does not make an extra one.
- **Restore fixed**: restoring a backup could fail with "must be owner of extension pg_trgm" (the database extensions
  belong to the database administrator account). Extensions are now left as they are during a restore.

### Import into a panel that already has data
- Two choices after the analysis:
  - **Import only the differences** (default): adds everything new and updates what changed since a previous import;
    nothing already on the panel is deleted.
  - **Replace the current database**: a clear warning lists what will be deleted (lines, resellers, MAG / Enigma2 devices,
    channels, movies, series, bouquets, packages, categories, EPG sources, providers, source proxies). A full backup is
    saved first (if it fails, nothing is deleted), connected customers are disconnected and channels stopped, then the
    selection is imported. Administrators, the groups created on the panel, servers and settings stay. Requires typing
    `REPLACE` (checked by the server too).
- Import history shows which imports replaced the data. An import left "running" by a panel restart (or by restoring a
  backup taken during an import) is now shown as stopped.

### Security
- Staff with only the Dashboard right no longer see the servers' addresses nor the provider accounts on the dashboard
  (they need the Servers / Providers rights, as on those pages).

## 1.2.121

### Bans tuned for real customers (compared with XC VM, fail2ban and CrowdSec)
- **An app repeating the same wrong login never blocks the IP** (like XC VM): only different wrong logins count; the same
  one repeated (old password, removed box) only counts beyond 10 times the limit, a real flood. Same rule on load
  balancers when the panel is unreachable.
- **Valid customers never make a ban permanent**: while an IP is blocked, valid line logins and registered boxes are refused
  but not counted (many customers can share one IP: mobile operators, hotels). It now takes 5 different wrong logins
  within 30 s (was 3); servers still on the old default 3 move to 5 once.
- **Missing pages**: missing logos, images, styles and scripts no longer count, and only different missing pages count.
- First short block is 5 minutes on new installs too.

### On-demand channels
- An on-demand channel closes by itself once its grace (Settings, seconds without viewers) has passed after its last viewer,
  TS or HLS, now checked every second (60 s grace: closed at about 61 s).
- A channel started from the panel (Start / Restart) gets a full grace, then closes by itself if nobody watches (before, it
  stayed on until Stop). 24/7 channels and recordings keep running.

### Panel
- Back from another app (phone, tab in the background): no more red "Failed to fetch". Refreshes pause while the page is
  hidden and run again when it is shown; a read lost to a sleeping connection is retried quietly (changes are never sent
  twice); a real outage says so clearly.

## 1.2.120

### Security Center
- **Two-stage bans**: the first attack blocks the IP for 5 minutes on every server; a new attack during that block makes
  the ban permanent (until an admin unbans it). Ordinary retries while blocked never make it permanent.
- **Brute force settings per type, tolerant of real customers** (Security center > Settings): line / Xtream logins,
  MAG / Enigma2 MAC addresses and SSH each have their own thresholds. Defaults: 10 wrong usernames or 10 unknown MACs
  from one IP in 10 minutes; a mistyped password never bans.
- **Permanent bans**: badge and count in the bans list, manual permanent ban, unban.
- **SSH brute force guard** on the main server and every load balancer (`nexpanel-sshguard` / `nexlb-sshguard`): a
  small root service that reads the SSH logins and blocks an attacker on all servers in its own nftables table. It
  works next to fail2ban (left as is). Defaults: 4 usernames, 10 failures, or 5 failures within 15 s, in 10 minutes;
  trying again while blocked makes the ban permanent. Installed and refreshed by the normal update.

### Access rights and sessions
- A limited admin can no longer edit his own group, manage groups or admins stronger than himself, nor grant pages he
  does not have (only full admins can).
- A new password ends the user's other sessions (own change, admin reset, parent reseller reset).
- **Admin lock**: a line disabled by an admin (form, bulk, mass edit, trial tool) can only be enabled again by an admin;
  its reseller sees an "Admin lock" badge. The XUI import keeps admin-disabled lines locked.
- MAG portal and Enigma2 sign-in refuse a disabled line (no channel list, no credentials).

### Privacy
- Playlists (get.php), XMLTV and Enigma2 menus are sent with `Cache-Control: no-store`.
- Secret settings stay masked in the answer of a settings save.
- Load balancers compare line passwords in constant time; provider addresses no longer appear in stream error logs.

## 1.2.119

### Security Center
- **The owner cannot be locked out by a false alarm**: for 24 hours after an admin signs in, requests from that IP
  are still checked and written to the security log, but never blocked nor banned (a ban for wrong line logins no
  longer locks that IP out of the panel either). Reseller sign-ins do not get this.

## 1.2.118

### Security Center (new page, System > Security Center)
- **Attacks are blocked on every server.** Each public request (panel, API, apps, playlists, streams) is checked
  before anything else: SQL injection, script injection (XSS), reading server files (`../`, `/etc/passwd`), command
  injection and Log4Shell/Shellshock (in any header, nested forms included), attack tools (sqlmap, Nikto, Nuclei...),
  probes for secret files (`.env`, `.git`, backups, phpMyAdmin, WordPress...), page scanning (40 missing panel pages
  in 60 s) and session or internal-key guessing (30 refused calls in 60 s). The attacker's IP is banned on every
  server (60 min by default); spoofed `X-Forwarded-For` / `X-Real-IP` headers do not get around it.
- **Never in the way of real viewers**: line passwords are never inspected (any character works) nor written to the
  log, stream segment URLs are skipped, your servers and the never-block lists are never blocked, and a signed-in
  admin lacking a permission is never banned. "Log only" mode writes attacks down without blocking anything.
- **Security log**: every attack with its IP, country, type, result, request and user agent (passwords and tokens
  masked), a 24 h chart, the most active attackers, and the banned IPs with ban / unban buttons.
- **Security checkup (report only, nothing is changed)**: protection settings, server key length, HTTPS, guessable
  admin passwords, sensitive files in the website folders, 16 leak tests on the public address of every server
  (internal API, admin API without signing in, secret files, server files, error messages), and database / internal
  ports reachable from another of your servers.

### Hardening
- Addresses typed by an admin (channel sources, stream probe, provider downloads, EPG guides and their redirects,
  reminder webhook) can no longer reach this server's private services (PostgreSQL, Valkey, the panel and engine
  control ports) nor the cloud metadata address. Private and local sources keep working.
- Panel logins, wrong panel passwords, panel login floods, admin pages refused by IP and areas refused by
  permission are written to the security log.
- Secret settings (TMDB key, reminder webhook) are no longer sent back to the browser (shown as `********`, kept when
  saved unchanged). Database errors no longer show PostgreSQL text. Panel pages carry `X-Content-Type-Options`,
  `Referrer-Policy` and `X-Frame-Options`, and no longer show the web server name.
- Line passwords are compared in constant time.

### Fixes
- `player_api.php` sent as a POST form (some apps do) answered an internal error: it works again.
- A broken query string (`%zz`) no longer gives an internal error.
- The top bar no longer overflows on phones.

## 1.2.117

### Live Streams (Stop)
- **Stop no longer disables a channel.** On an on-demand channel, Stop ends the running copy and the channel goes
  back to idle: it stays enabled and starts again with its next viewer. On a 24/7 channel, Stop really stops it: it
  stays enabled but is not restarted by the 24/7 keeper (nor by load balancers) until Start or Restart; viewers get
  the "offline" video meanwhile, and the channel shows "Stopped" (not "Disabled") in Live Streams.
- Start clears the stop (and still enables channels that an older version disabled with Stop); Restart clears it too.
- Quick Tools "Stop online channels" / "Stop down channels" follow the same rule; "Start every stopped channel"
  starts stopped and disabled channels again.
- A 24/7 channel stopped on purpose is no longer reported as down by the channel alerts.

## 1.2.116

### Streams (DASH)
- **Sound-only DASH channels (radio) play**: with no video, no keyframe brought the MPEG-TS tables (PAT/PMT), so
  players and the HLS output got none. Sound-only streams now get them first, then every second (radio and created
  channels already did; the rule now lives in the muxer for every source, DASH and fMP4 HLS included).
- **Durations written with years and months** (`P0Y0M0DT0H0M2.000S`, as some packagers write them) were read as 0:
  now counted as dash.js does (a year = 365 days, a month = 30 days).
- **availabilityStartTime without a time zone** was not read, which put the live point far off: now taken as UTC,
  as dash.js does (the same reader as the other MPD dates).

## 1.2.115

### Streams (lip sync, MPEG-TS)
- **One AAC frame per audio packet, sent next to the picture of its time** (as XC VM's engine, joy4 and mediamtx do).
  NexPanel grouped up to ~190 ms of sound in one packet and sent it once full, so the sound reached players about
  0.35 s after the picture of the same time (0.7 s for XC VM). Some players (IPTV Smarters' default player) could
  then start a session with the sound ahead of the lips and keep that offset until the channel was reopened.
- **Negative composition offsets in version 0 track runs** are read as negative (as XC VM does) instead of turning
  into a picture shown hours later.

## 1.2.114

### Streams (lip sync, MPEG-TS)
- **TS clock aligned on ffmpeg / XC VM**: the PCR now runs 0.7 s behind the video decode time (was 0.1 s), the
  room XC VM's output gives decoders. Players and boxes that follow the PCR (hardware decoding, VLC-based apps) had
  too little time to get the sound out with the picture. Timestamps themselves were already exact: measured frame by
  frame against the source, NexPanel and XC VM both play PrimeVideo channels with 0 ms between sound and picture.
- **Edit lists applied** to DASH / fMP4 tracks (audio priming, composition compensation), as ffmpeg and ExoPlayer do;
  absurd values (over 10 s) are ignored.
- **Negative composition offsets** (trun version 1): decode times move back so PTS >= DTS, the picture keeps its time.
- **Sound kept with the picture when a source goes back**: audio held for the next segment now follows the new
  offset (0.6 s of sound ahead of the picture for about a segment before).

## 1.2.113

### Streams (DASH / ClearKey)
- **Refused ad breaks now show the programme under them**, like XC VM. On SSAI channels (AWS MediaTailor:
  PrimeVideo FX, FXX, Citytv, Global News...) the ad server refuses many ads for everyone (401 / 503, checked from
  the XC VM server too), but the broadcast under the break is still on the content server, numbered on. When an ad
  break is refused, the engine now plays the programme's own segments for that time (same init, keys and tracks:
  nothing switches for the players) instead of a frozen picture. Ads that answer still play. The refusal is seen in
  the read-ahead, so the programme under the break is downloaded ahead and nothing waits. The frozen picture with
  silence stays only as the last resort (nothing under the break either).
- Each programme segment under a break plays at its **real time**: encoders cut short segments at every splice
  (0.7 s, 1.3 s...), so the times are learned from the segments themselves, not computed.
- **No picture hole at splices**: a segment running over a period boundary goes on from where it stopped (its key
  frame already went out) instead of waiting for the next key frame (1 to 2 s of frozen picture before).
- Channel stats: `filled` = pieces of programme played under refused ad breaks.

### Security
- Regression test: a viewer cannot pass a forged address, country, load-balancer certificate or internal key to the
  panel through the engine.

## 1.2.112

### Streams (DASH / ClearKey)
- **Ad breaks the ad server refuses** (401, 403, 5xx on their init or segments, seen on several PrimeVideo channels):
  like XUI, the break goes by in real time as a **frozen picture with silence**, then the programme follows at its
  time. Before, the engine retried each ad for seconds and the channel could reconnect. The delay behind the live
  edge is kept, viewers stay connected, the timeline stays continuous. HLS viewers get a discontinuity instead of
  the missing segments.
- A refused ad break when a channel starts no longer counts as "channel down": the channel starts with the
  programme after it.
- An init segment already refused is asked again briefly (2 s) and, refused again, is no longer waited for.
- **RAM**: 30 s of the live delay are downloaded in advance (the rest of the delay is margin), a played segment is
  freed after 15 s: about half the memory of 1.2.111 for DASH channels.
- **CPU**: with the live delay, manifests are read every 6 s at most often (the needed segments are listed long
  before), and an unchanged manifest is not parsed again.
- Like dash.js, Shaka Player and ExoPlayer (DASH-IF timing model): the source clock comes from the MPD's
  **UTCTiming** (http-xsdate, http-iso, http-head, direct; the manifest's Date header otherwise), and segments older
  than **timeShiftBufferDepth** are not asked for.
- One-frame audio holes at a period start are filled with silence.

## 1.2.111

### Streams (DASH / ClearKey)
- **Ad breaks (SSAI) played like on XUI**: every period of the manifest is played in order, ads included, on one
  continuous clock. Before, only the last period was read, so each content → ad switch could cut the channel
  ("no new segments") and left picture holes and sound cuts at the transitions.
- **Live delay** (new setting `dash_live_delay_s`, 60 s by default like XUI, in Settings > Source monitoring &
  reconnection): the channel plays that far behind the live edge and the gap downloads ahead, so a slow or
  missing segment, a manifest hiccup or a short source problem never reaches the viewers.
- Segments download in the background, a few at a time and in order; a slow one gets a second request in
  parallel; a segment not published yet is asked again until it is needed.
- Small gaps are filled (last picture, AAC silence) and overlaps trimmed: no jump back, steady audio/video sync.
- An ad break the ad server refuses is passed in one go and the programme after it follows without a stall.
- Starting a channel in an old period gone from the CDN (an expired ad break) now starts at the next one instead
  of failing; a source refused up to its live edge still switches to the "unavailable" video in about 0.1 s.
- HLS from DASH: same delay, `#EXT-X-DISCONTINUITY` at each period change, numbers that keep counting up.
- Read-ahead downloads stop with their channel.

## 1.2.110

### Security
- Go libraries updated: golang.org/x/crypto 0.59.0, golang.org/x/sys 0.50.0, coder/websocket 1.8.15 (govulncheck:
  no known vulnerability left, in the code or in the modules it requires).
- The internal key is compared in constant time (engine control port, engine handover, panel internal API).

## 1.2.109

### Channels
- **Restart on edit** (like XUI), next to Save in a channel's edit window, off each time you open it:
  - off: the channel keeps playing, nothing is cut; the new settings apply at its next restart (Restart button,
    scheduled restart, or its next reconnection to the source: a channel that is down picks them up at its next try);
  - on: the channel restarts where it is playing as soon as you save; its viewers reconnect by themselves.
  - Turning a channel off, or taking it off a server, still stops it there.
- **Mass Edit**: the same Restart on edit switch in step 3 (off by default); the check says what happens. Undo never
  restarts the channels.
- Other screens and the API work as before: a channel restarts only when its source settings change.

## 1.2.108

### Security
- **Relays between servers always over the encrypted link**: a main server that takes a channel from a load balancer
  now goes through the link too (before, the load balancer refused it and the channel could not start there).
- A newly linked server's certificate reaches every engine 10 minutes after the link is set up (and every engine
  reads its settings again every 10 minutes): from then on, a relay for that server without its certificate is
  refused.
- A server without its link certificate yet keeps serving relays in plain HTTP (no channel cut during an update).

## 1.2.107

### Import
- **An import from XUI brings each channel's scheduled restart** (days and time), like its other settings, for every
  channel. A channel with no schedule in XUI keeps the one set in NexPanel (none by default). Without an import, a
  fresh install has no scheduled restart.

## 1.2.106

### Channels
- No scheduled restart by default: a new channel, a fresh install and an import from XUI never set one (the import no
  longer copies XUI's schedule). Each channel restarts only if you set it (channel > Advanced > Auto restart, or Mass
  Edit).

## 1.2.105

### Channels
- **Scheduled restart per channel** (like XUI): in a channel's Advanced tab, pick the days (or Every day) and the time
  (HH:MM, 24 h) it restarts. The time is the panel's time zone (Settings). At that minute, every server that runs the
  channel restarts it, a few channels per second; viewers stay connected while the source reconnects. A channel that
  is not running (on demand, nobody watching) is left off. Each restart is written to the Activity log.
- The Live Streams list shows the restart time next to the mode; Mass Edit can set or remove the schedule on many
  channels at once (undo included).

## 1.2.104

### Security
- **Encrypted link between the main server and its load balancers**: the panel's orders, the load balancers' requests,
  the local copy of lines and the channel settings (source URLs, ClearKeys) no longer travel in clear between servers.
  TLS 1.3 on each server's existing HTTP port (no firewall change, viewers keep the same plain ports and URLs), each
  server known by the SHA-256 of its own certificate, handed over SSH (no certificate authority). The load balancer's
  private key is made once and never leaves it.
- **The load balancer key alone no longer works**: once a load balancer has its link, the main server accepts its
  requests only with its certificate, and the load balancer takes orders only from the main server's certificate.
  Plain HTTP stays accepted 6 hours after the link is set up (the previous engine finishes its last viewers), so a key
  seen on the network before is useless afterwards. Relays between servers use the link too.
- The engine's HTTP port answers TLS only to a NexPanel server (anyone else gets no certificate).

### How to turn it on
Update the main server, then click **Update** on each load balancer (Servers page or Updates page, one by one): the
Servers page then shows **encrypted link** next to it. TS viewers stay connected during the engine switch; HTTPS, VOD
and catch-up viewers may reconnect.

## 1.2.103

### Fixed
- **Valkey restarting every 90 seconds after updating to 1.2.102**: the bundled Valkey 8.1.12 cannot tell systemd it has
  started, so systemd stopped it after 90 s and started it again (the update also stopped before restarting the panel).
  The Valkey service now starts as a simple service. Servers already on 1.2.102 are fixed by this update.

### Security
- **Streaming engine built with Go 1.26.11** (was Go 1.25): fixes 33 Go security issues that reach the engine
  (HTTP server, TLS, certificate checks, URL and header parsing). `govulncheck` reports none left in the engine's code.
  The engine is switched during this update: TS viewers stay connected, HTTPS, VOD and catch-up viewers may reconnect.
- **Panel built with Erlang/OTP 27.3.4.20** (was 27.2): every OTP security fix since (SSH used to install load
  balancers and import over SSH, TLS, HTTP client).

## 1.2.102

### Security
- **Session tokens are no longer stored in Valkey**: Valkey keeps only a SHA-256 hash of each panel session, so its data
  files never hold a token that opens the panel. Everyone signs in again once after this update.
- **Private files readable by NexPanel only**, also fixed on servers installed before: Valkey data (sessions, live
  connections), database backups (Backups page and `/var/backups/nexpanel`) and the panel node cookie (`vm.args`).
  Other accounts on a shared server (for example another panel or web server) can no longer read them.
- **Valkey 8.1.12** (was 8.1.4): includes every Valkey security fix published since (CVE-2025-67733, CVE-2026-23479,
  CVE-2026-25243, CVE-2026-63639 and others). Valkey restarts once during the update; live connections are kept.
- The release is stopped if the installer stops keeping these files private or session tokens stop being hashed.

## 1.2.101

### Changed
- **Prebuffer 10 s by default** (Settings > Streaming > Prebuffer). Servers still on the old default (4 s) move to 10 s once
  with this update; a value you chose yourself is kept.

### Improved
- **Less CPU on the main server with load balancers**: the last heartbeat of each load balancer is kept in memory instead of
  being read again for every viewer. With 10 load balancers x 300 channels, a viewer's authorization goes from about 28 ms to
  about 1 ms of CPU (about 960 per second instead of 62), so a load balancer failover, when many viewers come back at once,
  no longer slows the panel down. The panel at rest uses less than half the CPU it used with the same load balancers.
- **Less CPU in the streaming engine**: the viewer write timeout is renewed once a second instead of on every write
  (about 5 % less CPU while sending video).

### Security
- The release is stopped if a key, token, password, private key, database dump or backup file ever reaches the
  repository or the release package.

## 1.2.100

### Added
- **SSL switch on every server**: the main server and each load balancer have an "Enable SSL (HTTPS)" switch.
  Off: links use HTTP and HTTPS requests are sent to the HTTP address. New servers and load balancers start with
  SSL off; servers that already have an active certificate keep SSL on.
- **Load balancer failover**: a load balancer whose link to the main server drops, or whose viewer port stops
  answering, gets no new viewers at once. Viewers of a channel assigned to several load balancers are sent to
  another online load balancer of that same channel (never back to the one that is down). It returns to rotation
  by itself when it answers again. Channels with a single load balancer are not moved.
- **Settings > Load balancing** (like XUI): how new viewers are spread (fewest connections, lowest % of max
  clients, lowest % of network speed, least bandwidth), treat on-demand servers equal, heartbeat interval, mark a
  server offline after, forget the viewers of a silent server after, new viewers while the main server is
  unreachable (local decision / allow / refuse), how long to keep accepting without the main server, update load
  balancers with the main server.
- **Edit load balancer**: GeoIP load balancing (countries, priority high / low / strict), network speed, private
  IP, timeshift only. Servers show a health badge when they are out of rotation.

### Fixed
- Servers with equal load now share new viewers instead of the first server getting all of them.
- "Lowest % of max clients" compares servers with and without a client limit correctly.

### Notes
- Invalid values are refused with a clear message naming the field.
- This update includes a new streaming engine. The engine switch keeps live viewers connected where possible, but
  some viewers (HTTPS, VOD, catch-up) can reconnect.

## 1.2.99

### Changed
- **Live streams**: the Source column shows **Direct Source** for ClearKey channels (instead of a provider name).

### Notes
- Panel-only update: the streaming engine is not restarted (channels keep playing).

## 1.2.98

### Added
- **Settings are checked before saving**: unknown settings, wrong types, numbers out of range (hours 0-23, ports,
  log days...), unknown choices, invalid addresses (webhook, speed test), country codes, box models, reminder days,
  ports to probe, IP / CIDR lists and dates are refused with a clear message; the page opens the tab of the field
  and names it. "Allowed admin IPs" cannot be saved without your own IP (no more locking yourself out).
- Backups schedule: an empty hour or keep value is refused instead of being saved as 0.

### Fixed
- A reseller's own domain typed without a port now gives the right playlist link everywhere (single line views too).
- Backup schedule settings have defaults on new installs.

### Changed
- The activity log of "Settings saved" only lists the settings that changed, and hides API keys and passwords.

### Notes
- Panel-only update: the streaming engine is not restarted (channels keep playing).

## 1.2.97

### Added
- **XC VM settings parity**, every new restriction off by default:
  - General: "Message in apps" (player API account message), maintenance **end date** (stops by itself) and
    maintenance for **apps too** (player API, playlists, guide, Enigma2, MAG portal answer the message).
  - Security: one IP per line **only for lines up to N connections**, **match IP by subnet** (/24, /64), **ISP lock
    switch**, **restrictions on playlists & API** (IP / user agent / ISP locks and countries also checked on
    get.php, xmltv.php, player API), **allowed countries**, **block hosting servers** and **block VPNs** (restreamer
    lines are not affected), **max simultaneous playlist / guide downloads** (429), **brute force** detection
    (different usernames or passwords, different MAC addresses), **maximum panel login attempts**, **log out on IP change**.
  - Hidden restreamers: XC VM / Xtream / XUI panels are also recognised by their user agent, at once.
  - Lines & Resellers: **HTTPS for reseller domains** (and the server port is added to a domain typed without one),
    **expiry reminders** (message on the MAG box, Telegram summary to the admins, webhook; days before the end,
    hour, text; "Send due reminders now").
  - Playlists & API: no M3U download for lines used by a MAG box.
  - Streaming: **load balancing method** (fewest connections, lowest % of max clients, least bandwidth).
  - MAG portal: "All" category, live format (TS / HLS), channel logos, preview logos, connection problem indicator,
    subtitles always on, default aspect ratio, playback limit (hours), allowed box models, models allowed to record,
    speed test URL, HTTP links only.
  - Logs: country and internet provider of each viewer in Connections and Connection history.
- **Live channels**: the Source column shows the name of the registered provider of the source playing.

### Changed
- "Subscription expiring soon" video: 7 days by default on new installs (like XC VM).

### Notes
- The streaming engine changes (countries, hosting / VPN networks, subnet matching on load balancers): the update
  hands the running viewers over to the new engine.

## 1.2.96

### Changed
- **"Refuse hidden restreamers" is now off by default** (Settings > Restreamers). Hidden restreamers are still detected
  and raise a resale alert; their connections are refused only if you turn this option on. Servers that installed
  1.2.95 get it turned off once by this update.

### Notes
- Panel-only release: same streaming engine as 1.2.95, the update leaves it running.

## 1.2.95

### Added
- **Telegram Bot** (System > Telegram Bot): alerts sent to your Telegram chats, in English, outbound only (no bot
  commands). Server offline or streaming engine restarted, high CPU / RAM / disk with limits per server, channel down,
  channel that keeps dropping (for the channels you pick, not all of them), updates available / finished / failed.
  Alerts name the server (Main, LB...) and the channel, are grouped into one message and calmed by a cooldown, and a
  "resolved" message follows when it is back. Checked every few seconds.
- **Restreamer lines**: an admin-only "Restreamer" switch on each line, and a new **Settings > Restreamers** tab:
  not watched for resold lines, never disconnected automatically, several IPs at once, no anti-flood limit, their own
  prebuffer, MPEG-TS / HLS kept for them when disabled for viewers, no M3U / XMLTV for them, skip the protection
  proxies.
- **Hidden restreamers** (like XC VM "detect restream"): a normal line watched from an IP that runs a streaming server
  (Xtream / XUI / XC VM panel, Flussonic, Wowza...) raises a resale alert; optionally its connections are refused, the
  line is disabled or the IP blocked. Each IP is checked once a day, in the background.
- **Lines**: several allowed IPs or ranges (CIDR) per line; lock a line to the internet provider of its first
  connection (with a reset); force a line onto a server; customer contact; private admin notes resellers never see.
- **"Subscription expiring soon" status video**: played once a day on the first channel opened during the last days of
  a subscription (3 by default), then the channel plays. Never for trials and restreamers.
- **Movies at the same time per line** (Settings > Lines & Resellers), like XC VM's max simultaneous downloads.
- **Resellers**: their own domain in the M3U links of their lines, their own package prices, and a new group
  permission "See connection history" (Activity > Connections).
- Import from XUI / XC VM now also brings restreamer lines, ISP lock, every allowed IP, admin notes and reseller domains.

### Notes
- This update changes the streaming engine: it is switched with the usual handover (viewers are moved, channel
  uptimes are kept).

## 1.2.94

### Fixed
- **The version at the bottom of the page could lag behind the installed version** (e.g. "NexPanel v1.2.91" while
  Updates said "Installed 1.2.92"): it was read once when the page was opened. The panel now re-reads the installed
  version every minute (and when you come back to the tab), so the sidebar and the footer always show it.
- **A tab opened before an update kept running the previous interface without telling you.** A green bar now appears
  under the top bar on every page ("NexPanel was updated to vX: reload the page to use the new version") with a
  Reload button. It pushes the page down, it never covers it.

### Notes
- Panel-only release: same streaming engine as 1.2.90–1.2.93, the update leaves it running everywhere.

## 1.2.93

### Fixed
- **Dashboard server cards show the server's NexPanel version.** 1.2.92 fixed the Updates page but the dashboard
  cards still showed the streaming engine's own version (v1.2.90). They now show the version the server runs; the
  engine version is shown on hover when it differs.

### Notes
- Panel-only release: same streaming engine as 1.2.90–1.2.92, the update leaves it running everywhere.

## 1.2.92

### Fixed
- **Server versions on the dashboard and the Updates page.** A server showed its streaming engine's own version
  (e.g. v1.2.90) after an update that left the engine running, as if it had not been updated. It now shows the
  NexPanel version it runs (the main server's version when it has the same engine); the engine version is shown
  next to it ("engine 1.2.90") or on hover when it differs.

### Notes
- Panel-only release: same streaming engine as 1.2.90/1.2.91, the update leaves it running everywhere.

## 1.2.91

### Added
- **Updates page: what the update did to the streaming engine.** After an update, the job card says whether the
  main server's engine was left running (channels stayed connected to their sources, uptime keeps counting),
  switched without cutting viewers, or restarted.

### Notes
- Panel-only release: the streaming engine is the same as 1.2.90 (same build id), so this update leaves it running
  on the main server and on the load balancers; channels are not reconnected.

## 1.2.90

### Changed
- **Updates that do not change the streaming engine leave it running** (main server and load balancers): the
  channels stay connected to their sources, nothing restarts. The engine now has its own version (1.2.90) and a
  build id (hash of its sources); the installer and the panel replace an engine only when its code changed. The
  update log says "same streaming engine, not touched" for those servers.
- **Engine switch without a pause for the viewers**: when the engine does change, a viewer watching in TS over HTTP
  (most IPTV apps, and load balancers pulling from the main server) now moves to the new engine only once the new
  engine plays the channel from its own source. Local test with a source that takes 4 s to answer: the pause went
  from 4.5 s to under 0.1 s. If the provider accepts only one connection per account, the previous way applies
  (a pause of a few seconds while the source reconnects, the viewer stays connected).
- After an engine switch the channels keep their uptime and no "online" line is added to every channel log.

### Notes
- The update **to** 1.2.90 is still handled by the 1.2.89 engine: expect the usual short pause once. The next
  updates use the new behaviour.
- HTTPS viewers stay on the previous engine until they leave (1 hour at most), as before.

## 1.2.89

### Changed
- **Update notice on every admin page**: a bar right under the top bar (it pushes the page down, it never covers
  it) as soon as a new NexPanel version is published, while an update runs, and when servers are left on an older
  version. "Later" now only makes the bar smaller until the next day instead of hiding it.
- The panel asks GitHub for new versions every 30 minutes (was 6 hours), and again when an admin has the panel open
  and the last answer is older than 15 minutes.
- **Renew box**: clear notice when the line never expires today (it gets a fixed expiry date after the renewal).
  Mass Edit warns the same way for lines that never expire when you renew them or add days.

## 1.2.88

### Changed
- **Mass Edit redone in 3 clear steps** on one page: 1. choose the items (ticked in the list, kept across pages,
  or everything matching the filters), 2. choose the changes with an "Add a change" button (search, grouped by
  theme; only the chosen changes are written), 3. check and apply.
  - **Before / after preview** on the first items, computed by the real update in a transaction that is rolled
    back, so it shows exactly what will be written.
  - **Impact warnings** in plain words: channels that restart, channels that stop or become on demand, lines that
    can no longer connect and connections cut, lines that lose their days left on a renewal, very large edits.
  - **Relative changes**: max connections and timeshift days up / down, notes "add a line".
  - **Renew lines with a package** in Mass Edit (same rule as the Renew button below).
  - **Undo the last mass edit** for 24 hours (values and bouquet membership put back).
- **Renew button (admin Lines and reseller My Lines)** opens a box to choose the package to apply. It shows the
  current and new expiry, the cost and balance for resellers, and an **alert when the connection count changes**
  (for example 1 to 2 connections, or back).

### Business rule
- Renewing with a package that has **another number of connections** than the line now starts the new period
  **today**: the days left on the current plan are **not carried over**. Same number of connections: the days left
  are kept and the package days are added (as before).

### Fixed
- Mass Edit: max connections can no longer be set below 1; decimal numbers get a clear message.

## 1.2.87

### Fixed
- **Load balancer down after two clicks on Update**: when the engine update of a load balancer / proxy was started
  twice within a few seconds, both uploads wrote the same file at the same time and the server could get a damaged
  engine that hangs at start (the server stops answering while systemd still shows it running). Now:
  - only one operation (install, engine update, server tool) runs at a time per server; a second click answers
    "Another operation is already running on this server";
  - the engine is uploaded under a unique name and its SHA-256 is checked on the server before anything is
    installed (a damaged upload changes nothing);
  - after a plain restart the new engine must be running and listening within 30 s, otherwise the previous engine
    is put back and restarted, and the update reports the error instead of "Update done".

## 1.2.86

### Added
- **Quick Tools** menu in the top bar (not in the side menu): about 40 one-click tools in 6 groups (channels,
  movies & series, lines, MAG & Enigma2, logs, general), always run on every server. Examples: start every stopped
  channel, restart down / online / stuck channels, close every connection, delete expired or trial lines, flush IP
  and device locks, clear logs, database clean-up. Each tool asks for confirmation and shows its result.
- **Mass Edit** page (top bar): change many items at once for live channels, movies, series, episodes and lines.
  Pick rows or "everything that matches" the filters, tick only the fields to change; the other fields are kept.
  Bouquets (add / remove / replace) and servers (add / remove / replace) included; lines can also be extended by N days.
- **Server tools** on the Servers page: restart services, reboot server (simple confirm), update binaries (load
  balancers and proxies), reinstall, restart all channels, disconnect everyone; plus "Update all binaries" and
  "Restart all services" buttons for every server.
- **Reconnection settings** (Settings > Streaming > Source monitoring & reconnection): retry interval once every
  source failed, instant reconnect after a drop, source 1 check interval, next to the existing attempts / delay /
  stall timeout. Defaults keep the previous behaviour.
- Group permissions `quick_tools` and `mass_edit`.

### Notes
- Restart services / Reboot / Reinstall of the **main** server use a small root helper added by the 1.2.86
  installer. Before 1.2.86 is installed, the panel shows "Install NexPanel 1.2.86 or newer on the main server first".
- Expiry date + "extend by N days" ticked together on lines: the extension is added to the new date.

## 1.2.85

### Added
- **Seamless engine switch during updates**: the server is not rebooted and the streaming engine is no longer
  restarted. The new engine starts next to the running one, takes over the ports, and:
  - live TS viewers on HTTP (Xtream `.ts`, M3U) are moved to the new engine on the same connection: playback goes
    on with a short jump of a fraction of a second;
  - HLS and DASH-as-HLS players keep their session: their next playlist and segments come from the new engine;
  - viewers on HTTPS, VOD / series downloads and catch-up stay on the old engine until they finish (1 hour at most, then their player reconnects to the new engine);
    meanwhile the new engine takes the channel from the old one instead of opening a 2nd connection to the provider.
  - always-on channels, recordings and catch-up recording switch once the new engine is ready.
- Load balancers and proxy servers updated from the panel use the same switch; while a server updates, new viewers
  are sent to another server of the group when there is one.

### Changed
- Engine service: `systemctl reload nexpanel-stream` (or `nexlb-stream`) now does the seamless switch; `restart`
  still does a full restart.
- If the new engine does not take over within 90 s, the previous binary is put back and the old engine keeps
  serving: no viewer is cut, the update reports the error.

### Notes
- Updating **to** 1.2.85 still restarts the engine once (the running 1.2.84 engine cannot hand over). Every
  update after 1.2.85 uses the seamless switch.

## 1.2.84

### Added
- Dashboard card **ClearKey channels refused by the provider**: ClearKey channels down because the source refuses
  them (401 / 403 token refused, 404 / 410 link gone, no key for the content), with the time they went down.
  Channels playing from a backup are not listed.
- **Missing key warning** on the channel row and in Edit > Advanced > ClearKey keys: every KID met in the content
  with its track and its state (key saved / no key / only saved key tried); the source test shows it too.
- Engine status per channel: `fail_kind` (refused, gone, unreachable, no_key), `failing_since`, and `drm`
  (number of keys, KIDs and their state; never the keys).
- README screenshots gallery.

### Changed
- Release notes on the Updates page show headings as text instead of `###`.
- Escape closes only the top window (a source test opened over the edit form no longer closes the form).
- The stream form no longer sends the live status object back to the panel when saving.

## 1.2.83

### Changed
- ClearKey channels (DASH / MPD and HLS fMP4) get the same fast "channel unavailable" as the other channels:
  - manifest refused (401, 403, 404, 410), init segment refused, or two media segments refused before anything
    played (expired CDN token): the channel is down at once (before: about 15 s of skipped segments, then retries);
  - missing ClearKey for the content (KID not in the channel keys) counts as a clear error too;
  - HLS viewers of a DASH channel get the multi-quality playlist only once the channel really plays, otherwise the
    "channel unavailable" playlist.
- A viewer waiting on a channel that just failed is answered within 0.1 s (was 0.25 s).

## 1.2.82

### Changed
- Channels whose source gives a clear error, **401, 403, 404, 410, connection refused or unknown domain**: the
  backup sources are tried at once (no waiting between them), and when every source refuses, viewers get the
  "channel unavailable" video in under a second (before: about 6 to 9 seconds). Timeouts and 5xx errors keep the
  normal retries.
- While the channel is down it is tried again every `reconnect_delay_s` (3 s by default), and at once when a viewer
  opens it (at most once per second). The "channel unavailable" video stops as soon as the channel plays again, so
  the player reconnects straight to it (before: the video could run for up to 10 minutes).
- Server tree: a parent server whose source refuses tells its child servers at once (HTTP 404 instead of 503), so
  they move to their own fallback right away.

## 1.2.81

### Fixed
- Installer: the release to install was replaced by the Ubuntu version name read from `/etc/os-release`
  (`VERSION="24.04.4 LTS (Noble Numbat)"`), so the download failed with "URL rejected: Malformed input". This broke
  one-click updates from the panel and `curl ... | sudo bash` installs. Releases 1.2.78 to 1.2.80 have this problem:
  install or update to 1.2.81 or later.

## 1.2.80

### Fixed
- Updates: **Update now** no longer creates an empty update when the only servers left behind are offline (they are
  updated once they are back online).
- Updates: **Later** is refused when no newer version exists (nothing to put off).
- Updates page: long words in the release notes and logs wrap instead of being cut.

## 1.2.79

### New
- Update notice at the top of every page of the panel (phones included): **See what's new and update** or **Later**
  (hidden until tomorrow); while an update runs it shows the progress with a **Follow the update** link.
- Ports are set per server in **Servers > Edit server** (main server, load balancers, proxies); the form says who is
  told about the change and the server list shows "Switching to port X…" until the server has opened its new port.

### Fixed
- When a load balancer or a proxy opens its new port, every engine is told right away (proxy servers kept relaying to
  the old port until the next server edit).
- Updates page: after a stopped update, each server keeps its state (failed with the reason, waiting).
- Installer (update mode) keeps the Valkey already in use when it is the same version or newer (its data files may not
  open in an older one) and keeps an existing `valkey.conf`. Releases now ship Valkey 8.1.4.
- Installer on a server shared with XC_VM / XUI: system packages are only installed when missing (nothing already
  there is upgraded), and network limits (`somaxconn`, socket buffers, open files) are only raised, never lowered.

## 1.2.78

### New
- **One-click updates** (Updates page, notice at the top of every page): checks the GitHub releases every 6 hours, shows the release
  notes, **Update now** or **Later** (reminder hidden until tomorrow). The main server is updated first by a root
  updater started by systemd (`nexpanel-update.path`), then the load balancers and proxy servers one at a time, each one
  back online with the new version before the next starts. A failure stops the rollout (other servers untouched);
  offline servers are skipped and can be updated later with **Update servers**. New permission `updates`.
- **Installer** (`install.sh`): installs or updates from the ready-made release files on Ubuntu 22.04 / 24.04 x86_64,
  default ports **80 / 443**, `--http-port` / `--https-port`, random admin password, firewall (ufw) rules.
- **Ports from the panel** (Servers > Edit server): HTTP and HTTPS ports of the main server, load balancers and proxies
  change live. The new port opens before the old one closes and connections already open on the old port keep playing;
  load balancers follow the main server to its new address. A port that cannot be opened is reported and the old one stays.
- **Proxy servers** (XUI style): new server role `proxy`, installed over SSH; "Enable proxy" on a server sends its
  viewers through a random online proxy (refused with 503 when none is online), so the server address is never shown.
- **Proxies menu**: one page for server protection (VPS proxies) and channel source proxies (SOCKS5 / HTTP).
- **Bouquet editor** rebuilt for phones and large catalogues: follow categories (new content joins automatically),
  add a whole category in one click, search, reorder live / movies / series, duplicate a bouquet, bulk "Add to bouquet".
- Categories page with Live TV / Movies / Series tabs.
- Ticket notifications in the top bar (unread badge, pop-up for new messages, count in the browser tab).
- Release workflow (GitHub Actions) building the panel, engine, web interface and Valkey into
  `nexpanel-linux-amd64.tar.gz`.

### Fixed
- A fresh install now gives the first administrator the Administrators group (the admin pages were refused until the
  schema was applied a second time).
- `np_tmdb:details/3` was not exported (watch folders TMDb lookups by language).

## 1.2.77
- Tickets, blocks (IP / CIDR, country, ASN, user agent, pushed live to every engine), resale alerts, MAG / Ministra
  portal, Enigma2, status videos (offline / banned / expired / too many connections), refunds.
- Per-load-balancer SSL (Let's Encrypt from the engine itself, sslip.io name or own domain).
- Engine CPU / memory work: fewer allocations, smaller DASH cache, self-adjusting Go memory limit (`NP_MEMLIMIT_MB=auto`).
- TV guide: prefix / suffix learning for automatic matching, better suggestions, guide search, per-channel guide and
  language, "Update all guides" queue, days to keep, minute offset.
- Live stream form in tabs, quality / audio / subtitle map per channel or per category, filters on every list.
- Watch folders with TMDb genre to category mapping.

## 1.2.76
- Load balancer link over WebSocket with a local copy of lines and catalogue on each load balancer (commit-safe
  change feed, fingerprint check and automatic full resync), local authorization in about 1 ms.
- LB install: engine upload streamed over SSH (seconds instead of minutes).
- Daily PostgreSQL backups (Backups page), timeshift clean-up when turned off.

## 1.1.x
- Import from XC_VM / XUI.one: over SSH (the source database is found automatically, read-only) or from a backup file
  restored into a private MariaDB. Re-running an import updates instead of duplicating.
- Native media: TS prober (codecs, resolution, languages), radios, created channels, scheduled recordings, VOD
  subtitles, expandable channel rows with full technical info.
- Member groups, sub-resellers without depth limit, administrators, access codes, ordered bouquets per line.
- Per-channel server tree with loopback, timeshift with retention and disk guard, native DASH / ClearKey engine,
  fast zapping (newest connection wins on a full line).

## 1.0.0 Beta
- First version: Erlang control plane, Go streaming engine, React interface, PostgreSQL + Valkey.
- Xtream API (player_api, get.php, xmltv.php), lines, packages, resellers with credits, live / VOD / series,
  categories, bouquets, EPG import, live connections, settings in tabs, load balancers installed over SSH,
  Let's Encrypt for the main server, catalogue cache, Redis on / off option.
