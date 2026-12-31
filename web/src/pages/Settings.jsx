import { useEffect, useState } from "react";
import { useSearchParams } from "react-router-dom";
import { Save, KeyRound, SlidersHorizontal, Link2, Radio, ShieldCheck, Users, Plug, ScrollText, Ban, Trash2, RefreshCw, Gauge, Tv2, Film, Upload, RotateCcw, Repeat2 } from "lucide-react";
import { api, auth, fmt } from "../api";
import { useAuth } from "../App";
import { FormFields } from "../Resource";
import { Button, Card, Field, IconBtn, Input, PageHead, Select, Tabs, Textarea, Toggle, useToast } from "../ui";
import { CardPreview, STYLES } from "./Cards";
import { FORMATS } from "./Business";

const T = (key, label, hint) => ({ key, label, hint, type: "toggle" });
const N = (key, label, hint) => ({ key, label, hint, type: "number" });
const S = (key, label, options, hint) => ({ key, label, hint, type: "select", stringValue: true, noEmpty: true, options: options.map(([value, l]) => ({ value, label: l })) });

/* tab -> [subcategory, fields][] */
const SECTIONS = {
  general: ["General", SlidersHorizontal, [
    ["Identity", [
      { key: "service_name", label: "Service name" },
      { key: "timezone", label: "Timezone", hint: "e.g. America/Toronto — shown to apps and used for the guide" },
    ]],
    ["Announcements", [
      { key: "message_of_day", label: "Message for resellers", type: "textarea", hint: "Shown at the top of every reseller dashboard. Leave empty to hide." },
      { key: "api_message", label: "Message in apps", hint: "Sent to Xtream apps in the account info (player API). Empty = the service name." },
    ]],
    ["Maintenance", [
      T("maintenance_mode", "Maintenance mode", "Resellers cannot log in or use the panel. Admins are not affected, viewers already watching keep watching."),
      { key: "maintenance_until", label: "Ends at", type: "datetime", hint: "Maintenance stops by itself at this time. Empty = until you turn it off." },
      T("maintenance_apps", "Apps too", "Player API, playlists, guide, Enigma2 and the MAG portal answer the message below while maintenance is on"),
      { key: "maintenance_message", label: "Message shown" },
    ]],
  ]],
  playlists: ["Playlists & API", Link2, [
    ["Addresses & protocol", [
      T("keep_protocol", "Keep protocol", "Apps connected over HTTPS get HTTPS links, apps on HTTP get HTTP links. Off: always HTTP."),
    ]],
    ["Xtream API & playlists", [
      { key: "api_container", label: "Default live output", type: "select", stringValue: true, placeholder: undefined, options: [{ value: "ts", label: "MPEG-TS (.ts)" }, { value: "m3u8", label: "HLS (.m3u8)" }], hint: "Used by get.php when the app does not ask for a format" },
      { key: "channel_order", label: "Channel order in apps", type: "select", stringValue: true, noEmpty: true, options: [{ value: "manual", label: "Category order, then channel order" }, { value: "bouquet", label: "Bouquet order (line's bouquets, then order inside each bouquet)" }], hint: "Like XUI: bouquet order follows the order set on each line/package and in Bouquets > Channel order" },
      T("category_duplicates", "Duplicate streams in legacy apps", "Like XC_VM: when an app (player API) asks the whole list, a channel, movie or series of several categories is given once in each of them, so apps that file the list by category themselves (XCIPTV…) fill every category; their All, Recently added and search then show it once per category. Off: the whole list gives it once, in its main category. An app asking one category always gets everything in it."),
      T("disable_player_api", "Disable player API", "Blocks Xtream apps (TiviMate, Smarters…). Streams keep working."),
      T("disable_playlist", "Disable M3U download", "Blocks get.php playlists"),
      T("disable_xmltv", "Disable XMLTV guide", "Blocks xmltv.php"),
      T("disable_playlist_ministra", "No M3U download for MAG lines", "Lines used by a MAG box cannot download get.php playlists"),
    ]],
    ["Movies and series (VOD)", [
      { key: "logo_dirs", label: "Logo folders on this server", type: "textarea", hint: "Like XC VM / XUI: a channel logo or a poster can be a file of these folders (one per line), given by its full path (/var/lib/nexpanel/logos/tf1.png), its name (tf1.png, sport/tf1.png) or as imported from XC VM / XUI (s:1:/images/tf1.png). Apps get it from this server at /images/<name>. PNG, JPEG, GIF or WebP, 8 MB at most; nothing else of the disk is served." },
      T("movie_year_append", "Add the year to movie and series names", "\"Dune\" becomes \"Dune (2021)\" in apps, playlists, MAG and Enigma2"),
      T("vod_sort_year", "Movies and series by year", "Newest year first (2026, 2025…), the last added first inside each year (a series by its latest episode). Comes before \"Newest movies first\""),
      T("vod_sort_newest", "Newest movies and series first", "Apps (player API): the movies added last first, and the series whose latest episode was added last first, like XC_VM. Off: alphabetical order (or bouquet order with Channel order in apps on bouquet order)"),
    ]],
  ]],
  performance: ["Performance", Gauge, [
    ["Redis (Valkey)", [
      T("redis_enabled", "Use Redis", "On (recommended): live connections, sessions and anti-flood counters are kept in memory. Off: they are stored in PostgreSQL instead (slower, like XUI without Redis). Switching moves everything over: nobody is disconnected or logged out."),
    ]],
    ["Catalogue cache", [
      T("cache_enabled", "Catalogue cache", "Channel/movie/series lists, playlists and guide are kept ready and refreshed instantly after every change. Works with or without Redis (in Redis when it is on, otherwise in the panel's own memory). Off: every app request reads the database."),
      N("cache_ttl_s", "Cache lifetime (seconds)", "Safety refresh; changes made in the panel apply immediately anyway"),
      { key: "cache_flush", label: "Clear cache", type: "custom", render: () => <FlushCache /> },
    ]],
  ]],
  streaming: ["Streaming", Radio, [
    ["Restart count (Live streams)", [
      S("restart_window", "Count restarts over", [["1h", "The last hour"], ["24h", "The last 24 hours"], ["7d", "The last 7 days"]], "Default of the Restarts column; each admin can pick another window on the Live streams page"),
      N("restart_warn", "Problem channel from (restarts or failed attempts)", "Over the window above: \"Problem channels\" lists the channels at this level; the Restarts count turns yellow at half and orange at this number"),
      N("online_colour_hours", "Online colour: last hours", "Online turns yellow or orange with the restarts (or failed attempts) of these last hours only, older ones keep it green (1 to 48)"),
      N("online_yellow", "Online yellow from (restarts)", "In the last hours above"),
      N("online_orange", "Online orange from (restarts)", "In the last hours above"),
    ]],
    ["Delivery", [
      T("disable_ts", "Disable MPEG-TS output", "Live channels only in HLS"),
      T("disable_hls", "Disable HLS output", "Live channels only in MPEG-TS"),
      N("client_prebuffer_s", "Prebuffer (seconds)", "Video already buffered sent to a new viewer so the channel starts instantly. 0 = start at the latest keyframe."),
      N("hls_segment_s", "HLS segment length (seconds)"),
      N("hls_list_size", "HLS playlist size (segments)", "3 to 30"),
      T("hls_read_native", "Read HLS sources in real time", "Like XC VM's \"Read native\" for HLS: a channel whose source is HLS (.m3u8) sends each segment at the pace it plays, about 1.5 segments behind the source, instead of all at once then nothing until the next one. Viewers, restreamers and child servers get a steady stream (a restreamer or a child server no longer drops a channel with long segments); what comes late goes out at 1.5x. DASH and MPEG-TS sources are not affected. Off: segments go out as soon as they are downloaded. Applies when a channel starts or reconnects"),
      { key: "abr_apps", label: "Apps that get every quality", type: "textarea", hint: "One per line, a part of the app's user agent (any case), e.g. MyApp/. On the channels with \"Every quality for apps\" on (Live streams > Edit > Map), a line watching from one of these apps gets every quality of the source in the HLS link (.m3u8) and the app's player picks the quality to its connection (adaptive bitrate). Other apps, and the MPEG-TS link, keep one quality. Empty = none." },
    ]],
    ["Load balancing", [
      S("split_by", "Send new viewers to", [["conn", "The server with the fewest connections"], ["maxclients", "The server with the lowest % of its max clients"], ["guar_band", "The server with the lowest % of its network speed"], ["band", "The server using the least bandwidth"]], "Among the servers of the channel that are online, answering and not full. Network speed is set in Servers > Edit"),
      T("ondemand_balance_equal", "Treat on-demand servers equal", "On: viewers are spread over every server of the channel, starting it where needed. Off (XUI): a server already playing the channel is used first"),
      N("lb_heartbeat_s", "Heartbeat interval (seconds)", "1 to 10. How often each server reports its viewers and load to the main server. Shorter = faster figures, more traffic"),
      N("lb_offline_after_s", "Mark a server offline after (seconds without heartbeat)", "10 to 300, at least 2 heartbeats. A load balancer whose link drops or whose port stops answering gets no new viewers at once, without waiting for this delay"),
      N("lb_orphan_conn_ttl_s", "Forget the viewers of a silent server after (seconds)", "30 to 3600, at least 3 heartbeats. Their connections stop counting toward the line's limit"),
      S("lb_offline_admission", "New viewers while the main server is unreachable", [["local", "Decided by the load balancer (local copy, limits applied)"], ["allow", "Let valid lines in without the connection limit"], ["deny", "Refuse them (viewers already watching keep playing)"]], "On each load balancer, after 30 s without an answer from the main server"),
      N("lb_partition_tolerance_h", "Keep accepting new viewers without the main server for (hours)", "0 = no limit. Past this delay a load balancer refuses new viewers until the main server answers again"),
      T("auto_update_lbs", "Update load balancers with the main server", "On: a NexPanel update installs the new streaming engine on each load balancer and proxy, one by one, after the main server. Off: use Update binaries on each server"),
    ]],
    ["On-demand channels", [
      N("idle_timeout_s", "Go offline after (seconds without viewers)"),
      N("on_demand_wait_s", "Max wait for the source to start (seconds)", "The viewer gets an error after this delay if the source does not answer"),
    ]],
    ["Source monitoring & reconnection", [
      N("stall_timeout_s", "Source stall timeout (seconds)", "No data for this long = source considered down (channels without backup; a single DASH source reconnects after 8 s without data once its buffer is empty, 12 s while its manifest still answers: its stalled segment is first asked again on a fresh connection). With backup sources, like XC VM: nothing received for 8 s (past when the next segment was due, and once a DASH buffer is empty; a slow download still brings data) = stalled: the source is asked again once with 3 s to bring something, then the backup starts, its viewers keep their connection"),
      N("dash_buffer_s", "DASH buffer (seconds)", "DASH / ClearKey channels download this many seconds ahead and play the same number of seconds behind live: a slow source, a missing segment or an ad break shorter than the buffer never reaches the viewers. More = steadier but further behind live, and about 1 MB of RAM per second for each 1080p channel. 6 to 120, used by the Custom profile"),
      S("latency_profile", "Live delay profile", [["custom", "Custom (the DASH buffer and prebuffer set here)"], ["stability", "Stability: 60 s buffer and delay, 10 s prebuffer"], ["balanced", "Balanced: 36 s buffer and delay, 8 s prebuffer"], ["low", "Low latency: 20 s buffer and delay, 6 s prebuffer"], ["auto", "Auto: per channel, 20 to 60 s from its buffer health"]], "A profile replaces the DASH buffer and the client prebuffer; each one plays as far behind live as it downloads ahead. Auto picks a channel's level when it starts or reconnects: further back after trouble, closer after 30 min without warning"),
      S("dash_buffer_health", "DASH buffer health", [["observe", "Measure and show only"], ["on", "Measure and act (pause a full read-ahead, rush the next segments when low)"], ["off", "Off"]], "Per channel: media ready ahead, segments in flight or missing, fill rate, state (Healthy, Good, Warning, Critical, Source down) in the stream stats"),
      N("stream_mem_limit_mb", "Channels RAM limit (MB)", "0 = no limit (measured only). Above 90 %, channels nobody watches download less ahead; above 100 %, every channel does"),
      T("mem_adaptive", "Adaptive channel memory", "A running channel without viewers for 2 min keeps a small buffer and downloads less ahead (the first viewer gets the full buffer back at once); a watched high-bitrate channel gets a buffer sized to its bitrate"),
      N("reconnect_attempts", "Retries per source (channels without backup)", "Attempts before a channel with a single source waits longer between tries (DASH: asked again every 0.5 s while nothing comes, each attempt with 3 to 5 s to bring something). With backup sources, a failed source gives way to the next one at once. Within 10 min of the last data, never more than 8 s between attempts"),
      N("reconnect_delay_s", "Delay between retries (seconds)", "Wait between two attempts while the sources are being tried"),
      N("down_retry_s", "Retry a down channel every (seconds)", "Once every source failed, the channel tries again at this pace. 0 = same as the delay between retries. A viewer arriving always triggers a new attempt at once."),
      T("dash_hedge_clearkey", "Duplicate downloads on ClearKey channels", "A segment at risk of coming too late (it plays soon and its download will not make it, or nothing comes) is asked once more on another connection; the first answer wins. A slow segment downloaded ahead with time to spare is never asked twice. With proxy switching on, the duplicate goes through another proxy of the same group. At most half more traffic per channel, one duplicate at a time. Off: one request per segment, asked again only if it fails."),
      T("dash_proxy_failover", "Proxy failover (failures only)", "On: when a channel's proxy fails (it cannot be reached, or answers Bad Gateway because it cannot reach the source) the channel goes by another proxy of its group (Proxies > Channel sources > Proxy groups) and the failing proxy is set aside 5 min, like dash.js and Shaka with several CDNs. A slow proxy keeps its channels; a proxy in no group has no backup. Off: a failing proxy keeps its channels down until it works again"),
      T("dash_proxy_switch", "Proxy switching inside a proxy group", "On: a segment late or failing on a channel's proxy is asked through another proxy of its group (Proxies > Proxy groups), and a proxy that keeps answering late is set aside 5 min. Off: each channel stays on its own proxy, retries and duplicates included"),
      T("fast_reconnect", "Instant reconnect after a drop", "A source that played and dropped is asked again at once (viewers keep their connection). Off: the normal delay applies."),
      T("priority_backup", "Return to source 1", "While a backup source plays, source 1 is checked regularly and used again once it works"),
      N("primary_check_s", "Check source 1 every (seconds)", "How often source 1 is tested while a backup plays (10 minimum)"),
      T("backup_stay_watched", "Stay on the backup while viewers watch", "With Return to source 1: a source 1 that works again is used only once nobody watches the channel (no switch under the viewers). A channel nobody watches goes back to source 1 at once. Off: back to source 1 as soon as it works"),
      { key: "default_user_agent", label: "Default source user agent" },
    ]],
    ["Transcode in Go (beta)", [
      N("logo_max_cores", "CPU cores per channel", "A transcoded channel (stream editor > Transcode) is decoded and encoded again in pure Go on the server playing it, in its own low-priority process. 0 = Automatic (recommended): the cores its picture needs, at most half of the server's. Measured on an old 2.6 GHz Xeon: about 16 cores for a 1080p 50 fps channel made 720p, 8 at 25-30 fps"),
      N("logo_max_height", "Automatic resolution (lines)", "For channels left on Automatic: a taller channel is made smaller to this height while it is transcoded (576 = SD, 720, 1080 = never smaller). A 50 fps channel needs about twice the cores of a 25 fps one; about 1-2 cores for a 360p-480p channel; full 1080p needs 20+ cores"),
      N("logo_cpu_stop_pct", "Stop transcoding when the server CPU reaches (%)", "Above it the channels play as they come, without transcode or logo (never stopped), tried again 5 min later"),
    ]],
    ["Timeshift (catch-up)", [
      N("archive_stop_disk_pct", "Stop recording when the disk is full at (%)", "Recording stops and you are warned on the dashboard and in the channel logs; it starts again by itself once space is freed. Recordings older than each channel's duration are deleted automatically."),
    ]],
    ["Viewer sessions", [
      N("user_auto_kick_hours", "Disconnect viewers after (hours)", "Closes connections older than this. Apps reconnect by themselves. 0 = never."),
    ]],
  ]],
  security: ["Security", ShieldCheck, [
    ["Line access", [
      T("case_sensitive_line", "Case-sensitive usernames", "Off: \"John\" and \"john\" are the same line"),
      T("disallow_empty_user_agents", "Block empty user agents", "Refuse players that do not identify themselves"),
      T("disallow_2nd_ip_con", "One IP per line at a time", "A line already playing from one IP cannot be used from another IP at the same time"),
      N("disallow_2nd_ip_max", "…only for lines up to (connections)", "Lines with more connections than this can play from several IPs. 0 = every line."),
      T("ip_subnet_match", "Match IP by subnet", "Addresses of the same /24 (IPv4) or /64 (IPv6) count as the same IP for \"One IP per line\""),
      T("enable_isp_lock", "Enable ISP lock", "Off: the \"Lock to internet provider\" of every line is ignored"),
      T("county_override_1st", "Override country with first connection", "Like XC VM: a line with 1 connection and no forced country gets the country of its first connection; viewers from other countries are then refused (Lines > Edit > Forced country, Off to reset it)"),
      T("restrict_playlists", "Restrictions on playlists & API", "The line's IP, user agent and ISP locks, the allowed countries and the server / VPN blocking also apply to playlists, the guide and the player API"),
    ]],
    ["Countries & networks", [
      { key: "allow_countries", label: "Allowed countries", hint: "Country codes separated by commas (e.g. CA, US, FR). Viewers from other countries are refused. Empty = every country. Restreamer lines are not affected." },
      T("block_streaming_servers", "Block hosting servers", "Refuse viewers connecting from data centres (AWS, Google Cloud, OVH, Hetzner…). Restreamer lines are not affected."),
      T("block_proxies", "Block VPNs", "Refuse viewers connecting through well-known VPN networks. Restreamer lines are not affected. More networks: System > Blocks (ASN)."),
    ]],
    ["Flood protection", [
      N("auth_flood_limit", "Failed logins before blocking an IP", "Wrong username/password on apps and streams. 0 = off."),
      N("auth_flood_seconds", "…within (seconds)"),
      N("ban_minutes", "Block duration (minutes)"),
      N("flood_limit", "Max requests per IP", "On stream and API URLs (not HLS segments). 0 = off."),
      N("flood_seconds", "…per (seconds)"),
      { key: "flood_ips_exclude", label: "Never block these IPs", type: "textarea", hint: "One IP or CIDR per line" },
      N("max_simultaneous_downloads", "Max simultaneous downloads", "Playlists and guide downloaded at the same time per line; the next ones get 429 Too Many Requests. Restreamers are not limited. 0 = off."),
    ]],
    ["Brute force", [
      N("bruteforce_username_attempts", "Different usernames or passwords", "An IP trying this many different usernames, or passwords for one username, is blocked. 0 = off."),
      N("bruteforce_mac_attempts", "Different MAC addresses", "An IP trying this many unknown MAC addresses on the MAG portal is blocked. 0 = off."),
      N("bruteforce_frequency", "…within (seconds)"),
    ]],
    ["Resale alerts", [
      T("resale_alerts", "Watch for resold lines", "Alert when a line plays from too many IPs or countries. Alerts only — nothing is blocked."),
      N("resale_window_min", "Time window (minutes)"),
      N("resale_extra_ips", "Extra IPs allowed", "Above the line's max connections within the window"),
      N("resale_max_countries", "Countries allowed", "Different countries within the window before an alert"),
    ]],
    ["Admin panel access", [
      { key: "allowed_ips_admin", label: "Allowed admin IPs", type: "textarea", hint: "One IP or CIDR per line. Empty = any IP. Make sure your own IP is in the list before saving." },
      N("login_flood", "Maximum login attempts", "Wrong passwords on the panel login before the IP waits 15 minutes. 0 = unlimited."),
      T("ip_logout", "Log out on IP change", "An admin or reseller session stops working when its IP address changes"),
    ]],
  ]],
  lines: ["Lines & Resellers", Users, [
    ["New lines", [
      N("new_line_max_connections", "Default max connections"),
      { key: "new_line_formats", label: "Default allowed formats", type: "multiselect", options: FORMATS },
    ]],
    ["Trials", [
      T("disable_trial", "Disable trials", "Resellers cannot create trial lines"),
    ]],
    ["Refunds", [
      N("refund_days", "Refund window (days)", "Refund & delete gives credits back only within this many days of the purchase"),
    ]],
    ["Movies & series", [
      N("max_vod_conns", "Movies or episodes at the same time per line", "0 = no limit other than the line's max connections"),
    ]],
    ["Reseller domains", [
      T("reseller_ssl_domain", "HTTPS for reseller domains", "Playlist links of resellers with their own domain use HTTPS (the server needs a certificate for that domain). Off: HTTP."),
    ]],
    ["Expiry reminders", [
      { key: "reminders_days", label: "Remind … days before the end", hint: "Comma-separated, e.g. 7,3,1. Each line gets one reminder at the smallest of these days its time left fits in. Trials are skipped." },
      N("reminders_hour", "Sent every day at (hour, 0-23)", "Panel timezone"),
      T("reminders_mag", "Message on the MAG box", "Shown on the line's MAG box until the viewer confirms it"),
      T("reminders_telegram", "Telegram summary to the admins", "One message listing the lines, sent to the chats of System > Telegram Bot"),
      { key: "reminders_webhook", label: "Webhook URL", hint: "Receives a POST with {\"event\": \"lines.expiring\", \"lines\": [...]}. Empty = off." },
      { key: "reminders_message", label: "Message", type: "textarea", hint: "{date}, {days} and {username} are replaced" },
      { key: "reminders_run", label: "Send now", type: "custom", render: () => <SendReminders /> },
    ]],
  ]],
  restreamers: ["Restreamers", Repeat2, [
    ["Restreamer lines", [
      T("restreamer_no_resale", "Not watched for resold lines", "Restreamer lines never raise a resold-line alert"),
      T("restreamer_no_kick", "Never disconnected automatically", "The automatic disconnection after X hours does not apply to them"),
      T("restreamer_multi_ip", "Several IPs at the same time", "\"One IP per line at a time\" does not apply to them"),
      T("restreamer_no_flood", "No anti-flood limit", "They can open many channels at once from the same IP"),
      T("restreamer_own_prebuffer", "Own prebuffer", "Restreamers get the prebuffer below instead of the viewers' one"),
      N("restreamer_prebuffer_s", "Restreamer prebuffer (seconds)", "Used when Own prebuffer is on. 0 = start at the latest keyframe."),
      T("disable_ts_allow_restream", "MPEG-TS stays on for restreamers", "When \"Disable MPEG-TS\" is on, restreamer lines can still use it"),
      T("disable_hls_allow_restream", "HLS stays on for restreamers", "When \"Disable HLS\" is on, restreamer lines can still use it"),
      T("disable_playlist_restreamer", "No M3U download for restreamers", "Restreamer lines cannot download get.php playlists"),
      T("disable_xmltv_restreamer", "No XMLTV guide for restreamers", "Restreamer lines cannot download xmltv.php"),
      T("restreamer_bypass_proxy", "Restreamers skip the protection proxies", "They connect straight to the server instead of being sent to one of its proxies"),
    ]],
    ["Hidden restreamers", [
      T("detect_restream", "Detect hidden restreamers", "A normal line watched from an IP that runs a streaming server (Xtream / XUI / XC VM panel, Flussonic, Wowza...) raises an alert in Business > Resale Alerts. Each IP is checked once a day."),
      T("restream_deny", "Refuse hidden restreamers", "Their connections are closed and refused for 24 h. Restreamer lines are never checked."),
      T("detect_restream_disable_line", "Disable the line", "The line is disabled when it is caught"),
      T("detect_restream_block_ip", "Block the IP", "The IP is added to System > Blocks"),
      { key: "detect_restream_ports", label: "Ports checked", hint: "Comma-separated. The IP is asked for the Xtream API on each port (2.5 s max)." },
    ]],
  ]],
  integrations: ["Integrations", Plug, [
    ["Cloudflare and reverse proxies", [
      T("cloudflare", "Panel is behind Cloudflare", "Use the real viewer IP sent by Cloudflare (CF-Connecting-IP). Only trusted when the request really comes from Cloudflare."),
      { key: "trusted_proxies", label: "Trusted proxies", type: "textarea", hint: "Your own reverse proxies in front of the servers (Nginx, HAProxy, Caddy...), one IP or CIDR per line, like Nginx set_real_ip_from. A request from one of them gives the viewer's real IP in the header below; any other request keeps the address it comes from. Cloudflare's addresses in the chain are recognised by themselves. If you use Allowed admin IPs, add your own IP there first." },
      { key: "real_ip_header", label: "Header with the viewer's IP", type: "custom", render: (v, set) => <RealIPHeader value={v.real_ip_header} onChange={(x) => set("real_ip_header", x)} />, hint: "Automatic: X-Forwarded-For (read from the right, past your proxies and Cloudflare), else X-Real-IP, CF-Connecting-IP, True-Client-IP." },
      { key: "realip_check", label: "Check", type: "custom", render: (v, set) => <RealIPCheck list={v.trusted_proxies || ""} onTrust={(x) => set("trusted_proxies", x)} /> },
    ]],
    ["TMDB (movie & series info)", [
      { key: "tmdb_api_key", label: "TMDB API key", hint: "API key (v3) or read access token from themoviedb.org > Settings > API. Enables the TMDB search in Movies and Series." },
      { key: "tmdb_language", label: "Language", hint: "e.g. en-US, fr-CA" },
    ]],
    ["TV guide", [
      N("epg_update_hour", "Daily guide update hour (0-23)"),
    ]],
    ["Watch folders", [
      N("watch_max_items", "Files added per folder per scan", "0 = every new file at once. The others are added at the next scans."),
    ]],
  ]],
  devices: ["MAG & Enigma2", Tv2, [
    ["MAG / Ministra portal", [
      T("disable_ministra", "Disable the MAG portal", "MAG boxes can no longer log in"),
      S("ministra_theme", "Portal theme", [["default", "Default"], ["emerald", "Emerald"], ["cappuccino", "Cappuccino"], ["digital", "Digital"], ["ocean_blue", "Ocean blue"]],
        "Look of the portal on the boxes, applied when a box starts. Portal address: http://your-domain:port/c/ or an access code of type MAG portal."),
      { key: "mag_message", label: "Message on MAG boxes", type: "textarea", hint: "Shown in My account > Information on the box. Leave empty to hide." },
      T("show_all_category_mag", "Show the \"All\" category", "First category of channels, movies and series on the box"),
      S("mag_container", "Live channels format", [["ts", "MPEG-TS (.ts)"], ["m3u8", "HLS (.m3u8)"]]),
      T("show_tv_channel_logo", "Channel logos"),
      T("show_channel_logo_in_preview", "Logos in the preview"),
      T("enable_connection_problem_indication", "Connection problem indicator"),
      T("always_enabled_subtitles", "Subtitles always on"),
      S("tv_channel_default_aspect", "Default aspect ratio", [["fit", "Fit"], ["big", "Zoom"], ["opt", "Optimal"], ["exp", "Expand"], ["cmb", "Combined"]]),
      N("playback_limit", "Stop after (hours of continuous playback)", "The box shows a warning and stops. 0 = never."),
      { key: "allowed_stb_types", label: "Allowed box models", hint: "Comma-separated, e.g. MAG250, MAG254, MAG322. Other models cannot log in. Empty = every model." },
      { key: "allowed_stb_types_for_local_recording", label: "Models allowed to record locally", hint: "Comma-separated. Empty = none." },
      { key: "test_download_url", label: "Speed test URL", hint: "File downloaded by the box's speed test" },
      T("mag_disable_ssl", "HTTP links only", "Boxes always get HTTP stream links, even when the portal is opened in HTTPS (old boxes)"),
    ]],
    ["Enigma2", [
      T("disable_enigma2", "Disable Enigma2 access", "Enigma2 boxes can no longer load the channel list"),
    ]],
  ]],
  videos: ["Status videos", Film, [
    ["Subscription expiring soon", [
      N("expiring_video_days", "Show it during the last (days)", "Played once a day on the first channel opened in MPEG-TS, then the channel plays. A reseller with his own Renewal Card (or your own, for the clients without a reseller): that card over the channel instead (MPEG-TS and HLS). Never for trials and restreamers. 0 = never."),
    ]],
  ]],
  logs: ["Logs", ScrollText, [
    ["Retention", [
      N("keep_activity_days", "Keep activity logs (days)"),
      N("keep_stream_logs_days", "Keep stream logs (days)"),
      T("save_closed_connections", "Save connection history", "Each finished connection is kept in Logs > Connection history"),
      N("keep_connections_days", "Keep connection history (days)"),
      N("keep_client_logs_days", "Keep client logs (days)", "Each refused connection attempt of a line in Logs > Client logs: wrong login, disabled or expired line, a lock, too many connections... with the username, password and address tried. 0 = not logged."),
      T("show_isps", "Log viewers' internet provider", "Country and internet provider of each viewer in Connections and Connection history"),
    ]],
  ]],
};

const IP_HEADERS = ["auto", "X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP", "True-Client-IP"];

function RealIPHeader({ value, onChange }) {
  const v = value || "auto";
  const other = !IP_HEADERS.includes(v);
  const opts = [...IP_HEADERS.map((h) => ({ value: h, label: h === "auto" ? "Automatic" : h })), { value: "other", label: "Other header..." }];
  return (
    <div className="flex flex-wrap gap-2">
      <Select data-testid="field-real_ip_header" value={other ? "other" : v} options={opts} onChange={(e) => onChange(e.target.value === "other" ? "X-Client-IP" : e.target.value)} />
      {other && <Input data-testid="field-real_ip_header-custom" value={v} onChange={(e) => onChange(e.target.value.trim())} placeholder="X-Client-IP" />}
    </div>
  );
}

// this page's own request, as the server saw it: who sent it, which forwarding headers, which IP was kept
function RealIPCheck({ list, onTrust }) {
  const [r, setR] = useState(null);
  const [err, setErr] = useState("");
  const load = async () => { setErr(""); try { setR(await api("/admin/settings/realip")); } catch (e) { setErr(e.message); } };
  useEffect(() => { load(); }, []);
  if (err) return <div className="text-[12px] text-red-300" data-testid="realip-check-error">{err}</div>;
  if (!r) return <div className="text-[12px] text-slate-500">Checking...</div>;
  const listed = list.split(/[\s,;]+/).includes(r.sender);
  const via = r.sender !== r.ip;
  return (
    <div className="text-[12px] text-slate-300 space-y-1.5" data-testid="realip-check">
      <div>Your IP as NexPanel sees it: <b data-testid="realip-check-ip">{r.ip}</b></div>
      <div>This page was sent to the server by <b data-testid="realip-check-sender">{r.sender}</b>{r.headers?.length ? <> with <span data-testid="realip-check-headers">{r.headers.join(", ")}</span></> : " without forwarding headers"}.</div>
      {via ? <div className="text-emerald-300" data-testid="realip-check-ok">Working: your real IP is read from the trusted proxy's header.</div>
        : r.headers?.length > 0 && !listed ? (
          <div className="flex flex-wrap items-center gap-2">
            <span className="text-amber-300" data-testid="realip-check-hint">If {r.sender} is your reverse proxy, trust it so the viewers' real IPs are used.</span>
            <Button data-testid="realip-trust-btn" onClick={() => onTrust((list.trim() ? list.trim() + "\n" : "") + r.sender)}>Trust {r.sender}</Button>
          </div>
        ) : listed ? <div className="text-amber-300" data-testid="realip-check-saved">{r.sender} is in the list: save the settings, then check again. If your IP is still the proxy's, choose the header your proxy sends.</div> : null}
      <button type="button" className="text-blue-300 hover:text-blue-200 underline-offset-2 hover:underline" onClick={load} data-testid="realip-check-again">Check again</button>
    </div>
  );
}

function FlushCache() {
  const toast = useToast();
  const flush = async () => { try { await api("/admin/cache/flush", { method: "POST" }); toast("Cache cleared"); } catch (e) { toast(e.message, "err"); } };
  return <Button onClick={flush} icon={RefreshCw} data-testid="cache-flush-btn">Clear cache now</Button>;
}

const fieldOf = (key) => {
  for (const [tab, [, , groups]] of Object.entries(SECTIONS))
    for (const [, fields] of groups) { const f = fields.find((x) => x.key === key); if (f) return { tab, label: f.label }; }
  return null;
};

function SendReminders() {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  const run = async () => {
    setBusy(true);
    try { const r = await api("/admin/reminders/run", { method: "POST" }); toast(r.error ? r.error : r.sent ? `${r.sent} reminder(s) sent` : "No line is due for a reminder (save your settings first)"); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return <Button onClick={run} loading={busy} icon={RefreshCw} data-testid="reminders-run-btn">Send due reminders now</Button>;
}

function PasswordCard() {
  const toast = useToast();
  const [f, setF] = useState({ current: "", new: "", confirm: "" });
  const [busy, setBusy] = useState(false);
  const save = async () => {
    if (f.new !== f.confirm) return toast("The new passwords do not match", "err");
    setBusy(true);
    try { await api("/auth/password", { method: "POST", body: { current: f.current, new: f.new } }); toast("Password changed"); setF({ current: "", new: "", confirm: "" }); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Card className="p-5 space-y-4" data-testid="password-card">
      <h2 className="font-mono text-sm font-semibold flex items-center gap-2"><KeyRound className="w-4 h-4 text-amber-300" />Change my password</h2>
      <div className="grid sm:grid-cols-3 gap-3">
        <Field label="Current password"><Input type="password" data-testid="pw-current-input" value={f.current} onChange={(e) => setF({ ...f, current: e.target.value })} /></Field>
        <Field label="New password"><Input type="password" data-testid="pw-new-input" value={f.new} onChange={(e) => setF({ ...f, new: e.target.value })} /></Field>
        <Field label="Confirm"><Input type="password" data-testid="pw-confirm-input" value={f.confirm} onChange={(e) => setF({ ...f, confirm: e.target.value })} /></Field>
      </div>
      <div className="flex justify-end"><Button variant="primary" loading={busy} onClick={save} data-testid="pw-save-btn">Update password</Button></div>
    </Card>
  );
}

export { PasswordCard };

function BlockedIps() {
  const toast = useToast();
  const [rows, setRows] = useState([]);
  const load = () => api("/admin/bans").then(setRows).catch(() => {});
  useEffect(() => { load(); }, []);
  const unban = async (ip) => { try { await api(`/admin/bans/${encodeURIComponent(ip)}`, { method: "DELETE" }); toast(`${ip} unblocked`); load(); } catch (e) { toast(e.message, "err"); } };
  return (
    <Card className="p-5 space-y-3" data-testid="blocked-ips-card">
      <div className="flex items-center justify-between">
        <h2 className="font-mono text-sm font-semibold flex items-center gap-2"><Ban className="w-4 h-4 text-rose-300" />Blocked IPs</h2>
        <IconBtn icon={RefreshCw} title="Refresh" onClick={load} data-testid="blocked-ips-refresh-btn" />
      </div>
      {rows.length === 0 ? <p className="text-[11px] text-slate-500" data-testid="blocked-ips-empty">No IP is blocked right now.</p> : (
        <div className="divide-y divide-white/5">
          {rows.map((r) => (
            <div key={r.ip} className="flex items-center justify-between py-1.5" data-testid={`blocked-ip-${r.ip}`}>
              <span className="font-mono text-xs">{r.ip}</span>
              <span className="flex items-center gap-3">{r.ttl < 0
                ? <span className="font-mono text-[11px] text-rose-300" data-testid={`blocked-left-${r.ip}`}>permanent</span>
                : <span className="font-mono text-[11px] text-slate-500" data-testid={`blocked-left-${r.ip}`}>{fmt.dur(r.ttl)} left</span>}
                <IconBtn icon={Trash2} tone="danger" title="Unblock" onClick={() => unban(r.ip)} data-testid={`unban-${r.ip}`} /></span>
            </div>
          ))}
        </div>
      )}
    </Card>
  );
}

const VIDEO_KINDS = [["offline", "Channel offline", "Shown when a channel cannot be played"], ["banned", "Line disabled or banned", "Shown to disabled or banned lines"],
  ["expired", "Subscription expired", "Shown when the line has expired"], ["expiring", "Subscription expiring soon", "Played once a day during the last days of the subscription"], ["connections", "Too many connections", "Shown when all the line's connections are in use, or to a device closed for a newer one"]];

// a status shows the admin's card (his words, the same for everybody, made once by the servers) or the video
function StatusCard({ kind, v, setV }) {
  const cards = v.status_cards || {};
  const c = cards[kind] || {};
  const set = (k, x) => setV({ ...v, status_cards: { ...cards, [kind]: { ...c, [k]: x } } });
  return (
    <div className="w-full grid lg:grid-cols-2 gap-4 pl-12" data-testid={`status-card-${kind}`}>
      <div className="space-y-3">
        <Field label="Title"><Input value={c.title || ""} maxLength={120} onChange={(e) => set("title", e.target.value)} data-testid={`status-card-title-${kind}`} /></Field>
        <Field label="Message" hint="The same card for every line, made once (like the video)">
          <Textarea rows={4} value={c.body || ""} maxLength={600} onChange={(e) => set("body", e.target.value)} data-testid={`status-card-body-${kind}`} />
        </Field>
        <Field label="Style"><Select value={c.style || "alert"} onChange={(e) => set("style", e.target.value)} options={Object.entries(STYLES).map(([value, label]) => ({ value, label }))} data-testid={`status-card-style-${kind}`} /></Field>
        {kind === "connections" && <p className="text-[11px] text-slate-500" data-testid="status-card-connections-hint">Shown like the video: to the place refused by "One IP per line at a time", or on its own picture for 10 s to a device closed for another device of its full line (the newest connection wins), or when the line has no connection left (MPEG-TS, HLS, movies).</p>}
      </div>
      <CardPreview value={{ title: c.title || "", body: c.body || "", style: c.style || "alert" }} />
    </div>
  );
}

function StatusVideos({ v, setV }) {
  const toast = useToast();
  const [list, setList] = useState([]);
  const [busy, setBusy] = useState("");
  const load = () => api("/admin/videos").then(setList).catch((e) => toast(e.message, "err"));
  useEffect(() => { load(); }, []); // eslint-disable-line react-hooks/exhaustive-deps
  const on = v.status_videos || {};
  const cards = v.status_cards || {};
  const upload = async (k, file) => {
    if (!file) return;
    setBusy(k);
    try {
      const CH = 4 * 1024 * 1024;
      for (let off = 0; off < file.size || off === 0; off += CH) {
        const done = off + CH >= file.size ? 1 : 0;
        const res = await fetch(`/api/admin/videos/${k}?offset=${off}&done=${done}`, { method: "POST", headers: { Authorization: "Bearer " + auth.token, "Content-Type": "application/octet-stream" }, body: file.slice(off, off + CH) });
        if (!res.ok) throw new Error((await res.json().catch(() => ({}))).error || "Upload failed");
        if (done) break;
      }
      toast("Video replaced — streaming servers pick it up within a minute");
      load();
    } catch (e) { toast(e.message, "err"); }
    setBusy("");
  };
  const reset = async (k) => {
    try { await api(`/admin/videos/${k}`, { method: "DELETE" }); toast("Back to the NexPanel video"); load(); } catch (e) { toast(e.message, "err"); }
  };
  return (
    <Card className="p-5 space-y-4" data-testid="status-videos-card">
      <div>
        <h2 className="font-mono text-sm font-semibold">Status cards & videos</h2>
        <p className="text-xs text-slate-400 mt-1">Played instead of an error: a card with your words or a video. With load balancers, they show them, never the main server. A video can be your own MPEG-TS (.ts) file, max 50 MB, 10–30 seconds recommended. Save settings to apply a switch or a card.</p>
      </div>
      {VIDEO_KINDS.map(([k, label, hint]) => {
        const it = list.find((x) => x.kind === k) || {};
        const isCard = !!(cards[k] || {}).on;
        const show = (x) => setV({ ...v, status_cards: { ...cards, [k]: { ...(cards[k] || {}), on: x === "card" } } });
        return (
          <div key={k} className="flex flex-wrap items-center gap-3 py-3 border-t border-white/5" data-testid={`status-video-${k}`}>
            <Toggle checked={on[k] !== false} onChange={(x) => setV({ ...v, status_videos: { ...on, [k]: x } })} testid={`status-video-toggle-${k}`} />
            <div className="w-80 shrink-0"><div className="text-sm">{label}</div><div className="text-[11px] text-slate-500">{hint}</div></div>
            <Tabs testid={`status-show-${k}`} value={isCard ? "card" : "video"} onChange={show} tabs={[["card", "Card", Tv2], ["video", "Video", Film]]} />
            <span className="text-[11px] font-mono text-slate-400" data-testid={`status-video-source-${k}`}>{isCard ? "Your card" : it.custom ? `Your video · ${fmt.bytes(it.size)}` : "NexPanel video"}</span>
            {!isCard && <div className="ml-auto flex gap-2">
              <label className="inline-flex items-center gap-1.5 h-8 px-3 rounded-md text-xs bg-slate-800 hover:bg-slate-700 cursor-pointer" data-testid={`status-video-upload-${k}`}>
                <Upload className="w-3.5 h-3.5" />{busy === k ? "Uploading…" : "Replace"}
                <input type="file" accept=".ts,video/mp2t" className="hidden" disabled={!!busy} onChange={(e) => { upload(k, e.target.files[0]); e.target.value = ""; }} data-testid={`status-video-file-${k}`} />
              </label>
              {it.custom && <IconBtn icon={RotateCcw} title="Use the NexPanel video" onClick={() => reset(k)} data-testid={`status-video-reset-${k}`} />}
            </div>}
            {isCard && <StatusCard kind={k} v={v} setV={setV} />}
          </div>
        );
      })}
    </Card>
  );
}

export default function SettingsPage() {
  const toast = useToast();
  const { info } = useAuth();
  const [sp, setSp] = useSearchParams();
  const tab = SECTIONS[sp.get("tab")] ? sp.get("tab") : "general";
  const [v, setV] = useState(null);
  const [busy, setBusy] = useState(false);
  useEffect(() => { api("/admin/settings").then(setV).catch((e) => toast(e.message, "err")); }, [toast]);
  const save = async () => {
    setBusy(true);
    try { setV(await api("/admin/settings", { method: "PUT", body: v })); toast("Settings saved"); } catch (e) {
      // a refused value: open its tab and name the field
      const f = e.data?.key && fieldOf(e.data.key);
      if (f) { setSp({ tab: f.tab }); toast(`${f.label}: ${e.data.reason}`, "err"); } else toast(e.message, "err");
    }
    setBusy(false);
  };
  const [, , groups] = SECTIONS[tab];
  return (
    <div className="space-y-4 rise" data-testid="settings-page">
      <PageHead title="Settings" sub={`Applied immediately to the panel and every streaming server · v${info.version || ""}`}>
        <Button variant="primary" icon={Save} loading={busy} onClick={save} disabled={!v} data-testid="settings-save-btn">Save settings</Button>
      </PageHead>
      <Card className="p-2"><Tabs testid="settings-tab" value={tab} onChange={(k) => setSp({ tab: k })} tabs={Object.entries(SECTIONS).map(([k, [l, I]]) => [k, l, I])} /></Card>
      {v && groups.map(([g, fields]) => (
        <Card key={g} className="p-5 space-y-4" data-testid={`settings-group-${g.toLowerCase().replace(/[^a-z]+/g, "-")}`}>
          <h2 className="font-mono text-sm font-semibold">{g}</h2>
          <FormFields fields={fields} value={v} set={(k, x) => setV((o) => ({ ...o, [k]: x }))} />
        </Card>
      ))}
      {tab === "security" && <><BlockedIps /><PasswordCard /></>}
      {tab === "videos" && v && <StatusVideos v={v} setV={setV} />}
    </div>
  );
}
