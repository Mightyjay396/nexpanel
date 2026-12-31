import { Radio, Film, Clapperboard, ListVideo, Users } from "lucide-react";
import { fmt } from "../api";
import { FORMATS, LINE_STATUS } from "./Business";
import { DAYS, restartText, restartProblem } from "./AutoRestart";
import { TMDB_LANGS } from "./Content";
import { countryName } from "../countries";
import { MAP_QUALITIES, audioList, langs, pretty, subsList, subsText, summary } from "./Tracks";

const CONTAINERS = ["mp4", "mkv", "avi", "ts", "m4v", "mov", "webm"].map((v) => ({ value: v, label: v }));
const STATES = [["online", "Online"], ["down", "Down"], ["stopped", "Stopped"], ["starting", "Starting"], ["on_demand", "On demand"], ["timeshift", "Timeshift"]]
  .map(([value, label]) => ({ value, label }));
const ENABLED = [{ value: "true", label: "Enabled" }, { value: "false", label: "Disabled" }];
const opts = (list) => (list || []).map((x) => ({ value: x.id, label: x.name }));
const cats = (kind) => (l) => opts((l.categories || []).filter((c) => c.kind === kind));
const yes = (r) => (r.enabled ? "yes" : "no");
const QUALITY = MAP_QUALITIES.map(([v, label]) => ({ value: v || "best", label }));
const MAP = "Map (tracks)";
const onOff = { on: "On", off: "Off" };
export const AUDIO_MODES = [["first", "First track only"], ["all", "Every track"], ["rule", "By language / format"]];
export const SUB_MODES = [["default", "Default (all offered)"], ["off", "Off"], ["all", "Every subtitle"], ["rule", "By language"]];

// type: bool | int | text | notes | select | formats | list | expiry | audio | subs | tree | overlay ; rel = can go up / down ; none = label of the empty choice
const F = {
  cat: (kind) => ({ key: "category_id", label: "Category", type: "select", options: cats(kind), none: "No category" }),
  enabled: (what) => ({ key: "enabled", label: "Enabled", type: "bool", hint: `Disabled ${what} cannot be watched`, on: "Enabled", off: "Disabled" }),
  proxy: { key: "proxy_id", label: "Source proxy", type: "select", options: (l) => opts(l.proxies), none: "No proxy (direct)" },
  ua: { key: "user_agent", label: "Source user agent", type: "text", hint: "Empty = default user agent" },
  headers: { key: "headers", label: "Source HTTP headers", type: "notes", hint: "One header per line" },
  server: { key: "server_id", label: "Server", type: "select", options: (l) => opts(l.servers), none: "None" },
  container: { key: "container", label: "Container", type: "select", options: () => CONTAINERS },
  year: { key: "year", label: "Year", type: "int" },
  genre: { key: "genre", label: "Genre", type: "text" },
  bouquets: { key: "bouquets", label: "Bouquets", type: "list", options: (l) => opts(l.bouquets) },
  others: (kind) => ({ key: "categories", label: "Other categories", type: "list", options: cats(kind), hint: "Extra categories, on top of the main one" }),
  direct: { key: "direct_source", label: "Direct source", type: "bool", hint: "Apps play the source URL directly (URL sources only)", on: "Direct", off: "Through the servers" },
  lang: { key: "tmdb_language", label: "TMDB language", type: "select", options: () => TMDB_LANGS, none: "Panel setting" },
  tmdb: (what) => ({ key: "tmdb", label: "Refresh from TMDB", type: "tmdb", hint: `Runs in the background after applying (about 4 ${what} per second). Not undoable.` }),
  vodServers: { key: "servers", label: "Servers", type: "list", options: (l) => opts(l.servers), hint: "Servers that deliver them (none: their file server). A file stays on one of the ticked servers" },
  age: { key: "age_rating", label: "Age rating", type: "text", hint: "PG-13, 13+..." },
  country: { key: "country", label: "Country", type: "text" },
};

export const KINDS = {
  streams: {
    label: "Live channels", one: "channel", icon: Radio, page: "streams",
    groups: ["General", "Playback", MAP, "Distribution", "Transcode", "Timeshift", "Guide (EPG)", "Provider"],
    cols: [{ key: "name", label: "Channel" }, { key: "category_name", label: "Category" },
      { key: "server_ids", label: "Servers", render: (r, l) => (r.server_ids || []).map((i) => (l.servers || []).find((s) => s.id === i)?.name || `#${i}`).join(", ") || "—" },
      { key: "always_on", label: "Mode", render: (r) => (r.always_on ? "24/7" : "On demand") }, { key: "enabled", label: "Enabled", render: yes }],
    filters: (l) => [["category_id", "All categories", [{ value: "none", label: "No category" }, ...cats("live")(l)]],
      ["server_id", "All servers", [{ value: "none", label: "No server" }, ...opts(l.servers)]], ["state", "Any status", STATES], ["enabled", "Enabled or not", ENABLED]],
    fields: [
      { ...F.cat("live"), group: "General" }, { ...F.enabled("channels"), group: "General" }, { key: "notes", label: "Notes", type: "notes", rel: true, group: "General" },
      { key: "logo", label: "Logo", type: "text", group: "General", hint: "An address (https://...) or a file saved on the server. Empty = no logo" },
      { key: "always_on", label: "Always on (24/7)", type: "bool", group: "Playback", hint: "Off = on demand: starts with the first viewer, and records no timeshift", on: "24/7", off: "On demand" },
      { ...F.proxy, group: "Playback" }, { ...F.ua, group: "Playback" }, { ...F.headers, group: "Playback" },
      { key: "tree_fallback", label: "Fallback to the source when the parent server is down", type: "bool", group: "Playback" },
      { key: "auto_restart", label: "Auto restart", type: "restart", group: "Playback", hint: "Restarts the channels that are running on these days at this time (panel time zone). No day = no scheduled restart" },
      { key: "map_video", label: "Video quality", type: "select", options: () => QUALITY, group: MAP, hint: "A quality the source does not have: the closest lower one" },
      { key: "map_adaptive", label: "Adaptive quality / ABR (beta)", type: "bool", group: MAP, ...onOff, hint: "Steps down when the server gets the source too slowly (DASH or HLS with several qualities); the same picture for every viewer" },
      { key: "map_rs_all", label: "Every quality for restreamers (beta)", type: "bool", group: MAP, ...onOff, hint: "Restreamer lines get every quality in the HLS link (DASH with several qualities)" },
      { key: "map_app_all", label: "Every quality for apps (beta)", type: "bool", group: MAP, ...onOff, hint: "The apps of Settings > Streaming get every quality in the HLS link: their player picks it" },
      { key: "map_audio", label: "Audio tracks", type: "audio", group: MAP, hint: "A channel without a matching track sends its first one" },
      { key: "map_subs", label: "Subtitles", type: "subs", group: MAP },
      { ...F.bouquets, group: "Distribution" }, { key: "servers", label: "Servers", type: "list", options: (l) => opts(l.servers), group: "Distribution", hint: "Servers that broadcast the channel" },
      { ...F.others("live"), group: "Distribution" },
      { key: "tree", label: "Relay tree", type: "tree", group: "Distribution", hint: "The server a server takes the channel from. Only the channels that have these servers change" },
      { key: "overlay", label: "Transcode in Go (beta)", type: "overlay", group: "Transcode", hint: "The transcode settings (logo, picture) of another channel, or off. Live channels only" },
      { key: "tv_archive", label: "Timeshift (catch-up)", type: "bool", group: "Timeshift", hint: "On: on demand channels become 24/7 (a channel must run to record)" }, { key: "tv_archive_days", label: "Timeshift days", type: "int", rel: true, group: "Timeshift" },
      { key: "archive_server_id", label: "Timeshift server", type: "select", options: (l) => opts(l.servers), none: "None", group: "Timeshift" },
      { key: "epg_source_id", label: "Guide source", type: "select", options: (l) => opts(l.epg_sources), none: "No guide source", group: "Guide (EPG)" },
      { key: "epg_lang", label: "Guide language", type: "text", group: "Guide (EPG)", hint: "e.g. fr, en" },
      { key: "sync_name", label: "Name follows the provider", type: "bool", group: "Provider", hint: "Checked every 15 minutes. Channels not imported from a provider are linked by their source address (provider link)", on: "Follows", off: "Kept" },
      { key: "sync_logo", label: "Logo follows the provider", type: "bool", group: "Provider", on: "Follows", off: "Kept" },
    ],
  },
  movies: {
    label: "Movies", one: "movie", icon: Film, page: "movies",
    cols: [{ key: "name", label: "Movie" }, { key: "year", label: "Year" }, { key: "category_name", label: "Category" }, { key: "container", label: "Container" }, { key: "enabled", label: "Enabled", render: yes }],
    filters: (l) => [["category_id", "All categories", [{ value: "none", label: "No category" }, ...cats("movie")(l)]], ["server_id", "All servers", opts(l.servers)], ["enabled", "Enabled or not", ENABLED]],
    groups: ["General", "TMDB", "Source", "Distribution"],
    fields: [{ ...F.cat("movie"), group: "General" }, { ...F.enabled("movies"), group: "General" }, { ...F.year, group: "General" }, { ...F.genre, group: "General" },
      { ...F.age, group: "General" }, { ...F.country, group: "General" },
      { ...F.tmdb("movies"), group: "TMDB" }, { ...F.lang, group: "TMDB" },
      { ...F.proxy, group: "Source" }, { ...F.ua, group: "Source" }, { ...F.headers, group: "Source" }, { ...F.container, group: "Source" }, { ...F.server, group: "Source" },
      { ...F.direct, group: "Source" }, { ...F.vodServers, group: "Source" }, { ...F.others("movie"), group: "Distribution" }, { ...F.bouquets, group: "Distribution" }],
  },
  series: {
    label: "Series", one: "series", icon: Clapperboard, page: "series",
    cols: [{ key: "name", label: "Series" }, { key: "year", label: "Year" }, { key: "category_name", label: "Category" }, { key: "episode_count", label: "Episodes" }, { key: "enabled", label: "Enabled", render: yes }],
    filters: (l) => [["category_id", "All categories", [{ value: "none", label: "No category" }, ...cats("series")(l)]], ["enabled", "Enabled or not", ENABLED]],
    groups: ["General", "TMDB", "Distribution"],
    fields: [{ ...F.cat("series"), group: "General" }, { ...F.enabled("series"), group: "General" }, { ...F.year, group: "General" }, { ...F.genre, group: "General" },
      { ...F.age, group: "General" }, { ...F.country, group: "General" },
      { ...F.tmdb("series (with their seasons and episodes)"), group: "TMDB" }, { ...F.lang, group: "TMDB" },
      { ...F.others("series"), group: "Distribution" }, { ...F.bouquets, group: "Distribution" }],
  },
  episodes: {
    label: "Episodes", one: "episode", icon: ListVideo, page: "series", series: true,
    groups: ["General", "Move", "TMDB", "Source"],
    cols: [{ key: "series_name", label: "Series" }, { key: "title", label: "Episode" }, { key: "season", label: "Season" }, { key: "episode", label: "Ep." },
      { key: "container", label: "Container" }, { key: "enabled", label: "Enabled", render: yes }],
    filters: (l) => [["category_id", "All categories", [{ value: "none", label: "No category" }, ...cats("series")(l)]],
      ["bouquet_id", "All bouquets", [{ value: "none", label: "In no bouquet" }, ...opts(l.bouquets)]],
      ["server", "All servers", [{ value: "none", label: "No server (URL source)" }, ...opts(l.servers)]],
      ["container", "All containers", CONTAINERS], ["enabled", "Enabled or not", ENABLED]],
    fields: [{ ...F.enabled("episodes"), group: "General" },
      { key: "series_id", label: "Move to the series", type: "series", group: "Move", hint: "Season and episode numbers stay the same" },
      { key: "season", label: "Move to the season", type: "int", group: "Move" },
      { ...F.tmdb("series"), label: "Refresh their series from TMDB", group: "TMDB" },
      { ...F.container, group: "Source" }, { ...F.proxy, group: "Source" }, { ...F.server, group: "Source" }, { ...F.direct, group: "Source" }, { ...F.vodServers, group: "Source" }],
  },
  lines: {
    label: "Lines", one: "line", icon: Users, page: "lines",
    groups: ["Subscription", "Account", "Access"],
    cols: [{ key: "username", label: "Username" }, { key: "owner_name", label: "Owner", render: (r) => r.owner_name || "Admin" }, { key: "package_name", label: "Package", render: (r) => r.package_name || "—" },
      { key: "max_connections", label: "Conn." }, { key: "expires_at", label: "Expires", render: (r) => (r.expires_at ? fmt.expiry(r.expires_at) : "Never") }],
    filters: (l) => [["status", "Any status", LINE_STATUS], ["owner_id", "All owners", [{ value: "none", label: "Admin" }, ...opts(l.resellers)]], ["package_id", "All packages", opts(l.packages)]],
    fields: [
      { key: "expiry", label: "Expiry / renewal", type: "expiry", group: "Subscription", hint: "Set a date, never expire, add days or renew with a package" },
      { key: "max_connections", label: "Max connections", type: "int", rel: true, min: 1, group: "Subscription" },
      { key: "package_id", label: "Package (label only)", type: "select", options: (l) => opts(l.packages), none: "No package", group: "Subscription", hint: "Only the label: use Renew to apply a package" },
      { ...F.enabled("lines"), group: "Account" }, { key: "is_trial", label: "Trial", type: "bool", group: "Account", on: "Trial", off: "Paid" },
      { key: "force_proxy", label: "Force proxy (anti-block)", type: "bool", group: "Account", on: "Through a proxy", off: "Normal" },
      { key: "is_restreamer", label: "Restreamer", type: "bool", group: "Account", on: "Restreamer line", off: "Normal line", hint: "Follows the rules of Settings > Restreamers" },
      { key: "contact", label: "Customer contact", type: "text", group: "Account", hint: "Phone, email or Telegram" },
      { key: "admin_notes", label: "Admin notes", type: "notes", rel: true, group: "Account", hint: "Private: resellers never see them" },
      { key: "owner_id", label: "Owner (reseller)", type: "select", options: (l) => opts(l.resellers), none: "Admin", group: "Account" },
      { key: "notes", label: "Notes", type: "notes", rel: true, group: "Account" },
      { ...F.bouquets, group: "Access" }, { key: "allowed_formats", label: "Allowed formats", type: "formats", group: "Access" },
      { key: "lock_ip", label: "Locked IP", type: "text", group: "Access", hint: "Empty = no IP lock" }, { key: "lock_ua", label: "Locked app (user agent)", type: "text", group: "Access", hint: "Empty = no app lock" },
      { key: "forced_country", label: "Forced country", type: "country", group: "Access", hint: "Off = no country lock (the line follows the allowed countries)" },
      { key: "force_server_id", label: "Server", type: "select", options: (l) => opts(l.servers), none: "Automatic (least loaded)", group: "Access", hint: "The server the lines always watch from" },
      { key: "isp_lock", label: "Lock to provider", type: "bool", group: "Access", on: "Locked", off: "Off", hint: "Only allow the internet provider of its first connection" },
    ],
  },
};

export const fieldOf = (kind, key) => KINDS[kind].fields.find((f) => f.key === key);

// a package renewal sets these itself
export const RENEW_SETS = ["package_id", "max_connections", "allowed_formats", "bouquets", "is_trial"];
export const renewing = (changes) => changes.some((c) => c.key === "expiry" && c.mode === "renew");

export function newChange(f) {
  switch (f.type) {
    case "bool": return { key: f.key, value: true };
    case "int": return { key: f.key, mode: "set", value: "" };
    case "notes": return { key: f.key, mode: "set", value: "" };
    case "formats": return { key: f.key, value: ["ts", "m3u8"] };
    case "list": return { key: f.key, mode: "add", value: [] };
    case "expiry": return { key: f.key, mode: "extend", value: 30 };
    case "text": return { key: f.key, value: "" };
    case "country": return { key: f.key, value: "" };
    case "restart": return { key: f.key, value: { days: DAYS.map(([d]) => d), at: "04:00" } };
    case "tmdb": return { key: f.key, mode: "fill" };
    case "audio": return { key: f.key, mode: "first", value: { langs: "", fmt: "*", ad: false } };
    case "subs": return { key: f.key, mode: "default", value: "" };
    case "tree": return { key: f.key, value: { server: undefined, parent: 0 } };
    case "overlay": return { key: f.key, mode: "copy", value: undefined };
    default: return { key: f.key, value: undefined };
  }
}

// what is still missing in a change (null = ready)
export function missing(c, f) {
  const num = (v, min = 0) => v !== "" && v !== null && v !== undefined && Number.isInteger(Number(v)) && Number(v) >= min;
  switch (f.type) {
    case "int": return num(c.value, c.mode === "set" ? f.min ?? 0 : 0) ? null : `Enter a whole number${c.mode === "set" && f.min ? ` (at least ${f.min})` : ""}`;
    case "select": return c.value === undefined ? "Choose a value" : null;
    case "list": return c.mode !== "replace" && !c.value.length ? "Pick at least one" : null;
    case "formats": return c.value.length ? null : "Keep at least one format";
    case "restart": return restartProblem(c.value);
    case "series": return c.value ? null : "Pick the series";
    case "subs": return c.mode === "rule" && !langs(c.value).length ? "Enter at least one language (e.g. fra)" : null;
    case "tree": return !c.value.server ? "Choose the server" : c.value.server === c.value.parent ? "A server cannot take the channel from itself" : null;
    case "overlay": return c.mode === "copy" && !c.value ? "Pick the channel to copy from" : null;
    case "notes": return c.mode === "append" && !c.value ? "Enter the line to add" : null;
    case "expiry": return { date: c.value ? null : "Pick a date", never: null, extend: Number(c.value) > 0 ? null : "Enter a number of days", renew: c.value ? null : "Choose a package" }[c.mode];
    default: return null;
  }
}

export function buildBody(kind, changes) {
  const set = {}, delta = {}, body = {};
  changes.forEach((c) => {
    const f = fieldOf(kind, c.key);
    if (c.key.startsWith("map_")) body.tracks = { ...body.tracks, [c.key.slice(4)]: mapValue(c, f) };
    else if (f.type === "tree") body.tree = { server_id: c.value.server, parent_id: c.value.parent };
    else if (f.type === "overlay") body.overlay = c.mode === "off" ? { mode: "off" } : { mode: "copy", from: c.value };
    else if (f.type === "list") body[c.key] = { mode: c.mode, ids: c.value };
    else if (f.type === "tmdb") body.tmdb = c.mode;
    else if (f.type === "expiry") {
      if (c.mode === "date") set.expires_at = c.value;
      else if (c.mode === "never") set.expires_at = null;
      else if (c.mode === "extend") body.extend_days = Number(c.value);
      else body.renew_package_id = Number(c.value);
    } else if (f.type === "int") {
      if (c.mode === "set") set[c.key] = Number(c.value); else delta[c.key] = { op: c.mode, value: Number(c.value) };
    } else if (f.type === "notes" && c.mode === "append") delta[c.key] = { op: "append", value: c.value };
    else set[c.key] = c.value ?? null;
  });
  if (Object.keys(set).length) body.set = set;
  if (Object.keys(delta).length) body.delta = delta;
  return body;
}

function mapValue(c, f) {
  if (f.type === "audio") return audioList(c.mode, c.value.langs, c.value.fmt, c.value.ad);
  if (f.type === "subs") return subsList(c.mode, c.value);
  if (c.key === "map_video") return c.value === "best" ? "" : String(c.value);
  return c.value;
}
const srvName = (l, id) => (Number(id) ? (l.servers || []).find((s) => s.id === Number(id))?.name || `#${id}` : "the source");

// one sentence per change, for the summary
export function sentence(kind, c, l) {
  const f = fieldOf(kind, c.key);
  const v = (x) => show({ bouquets: "bouquet_ids", servers: "server_ids", categories: "category_ids" }[c.key] || c.key, x, l);
  switch (f.type) {
    case "list": return `${{ add: "Add to", remove: "Remove from", replace: "Only in" }[c.mode]} ${f.label.toLowerCase()}: ${v(c.value) || "none"}`;
    case "expiry": return { date: `Expiry set to ${fmt.dateTime(c.value)}`, never: "Never expires", extend: `Expiry +${c.value} days`, renew: `Renew with ${(l.packages || []).find((p) => p.id === Number(c.value))?.name || "a package"}` }[c.mode];
    case "int": return c.mode === "set" ? `${f.label} = ${c.value}` : `${f.label} ${c.mode === "add" ? "+" : "−"}${c.value}`;
    case "notes": return c.mode === "append" ? `${f.label}: add “${c.value}”` : c.value ? `${f.label} replaced` : `${f.label} cleared`;
    case "bool": return `${f.label}: ${c.value ? f.on || "Yes" : f.off || "No"}`;
    case "country": return `${f.label}: ${c.value ? `${countryName(c.value)} (${c.value})` : "Off"}`;
    case "restart": return `${f.label}: ${restartText(c.value) || "none"}`;
    case "tmdb": return c.mode === "replace" ? "Replace the info with TMDB" : "Fill the empty info from TMDB";
    case "select": { const o = c.value === null ? f.none : f.options(l).find((x) => String(x.value) === String(c.value))?.label; return `${f.label} = ${o || v(c.value)}`; }
    case "series": return `Moved to series #${c.value}`;
    case "audio": { const a = mapValue(c, f); return `${f.label}: ${a.length ? a.map(pretty).join(", ") : "first track"}`; }
    case "subs": return `${f.label}: ${subsText(mapValue(c, f))}`;
    case "tree": return `${f.label}: ${srvName(l, c.value.server)} takes the channel from ${srvName(l, c.value.parent)}`;
    case "overlay": return c.mode === "off" ? `${f.label}: off` : `${f.label}: copied from channel #${c.value}`;
    default: return `${f.label} = ${v(c.value)}`;
  }
}

const LOOK = { category_id: "categories", proxy_id: "proxies", server_id: "servers", force_server_id: "servers", archive_server_id: "servers", epg_source_id: "epg_sources", owner_id: "resellers", package_id: "packages" };
const NAMES = { tracks: "Map", server_tree: "Relay tree", overlay: "Transcode", category_ids: "Other categories", bouquet_ids: "Bouquets", server_ids: "Servers", expires_at: "Expiry", package_id: "Package", max_connections: "Max connections", allowed_formats: "Formats", is_trial: "Trial", enabled: "Enabled" };
export const keyLabel = (kind, k) => fieldOf(kind, k)?.label || NAMES[k] || k;

export function show(k, v, l) {
  if (k === "auto_restart") return restartText(v) || "none";
  if (k === "tracks") return summary(v || {});
  if (k === "overlay") return v?.on ? "On" : "Off";
  if (k === "server_tree") return Object.entries(v || {}).filter(([, p]) => Number(p) > 0).map(([s, p]) => `${srvName(l, s)} ← ${srvName(l, p)}`).join(", ") || "all from the source";
  if (v === null || v === undefined || v === "") return k === "owner_id" ? "Admin" : k === "expires_at" ? "Never" : "—";
  if (typeof v === "boolean") return v ? "Yes" : "No";
  if (LOOK[k]) return (l[LOOK[k]] || []).find((x) => x.id === v)?.name || `#${v}`;
  if (k === "bouquet_ids" || k === "server_ids" || k === "category_ids")
    return v.map((i) => (l[{ bouquet_ids: "bouquets", server_ids: "servers", category_ids: "categories" }[k]] || []).find((x) => x.id === i)?.name || `#${i}`).join(", ") || "none";
  if (k === "allowed_formats") return v.map((x) => FORMATS.find((o) => o.value === x)?.label || x).join(", ");
  if (k === "expires_at") return fmt.expiry(v);
  const s = String(v).replace(/\n/g, " ⏎ ");
  return s.length > 44 ? `${s.slice(0, 43)}…` : s;
}

export function ago(iso) {
  const s = Math.max(0, (Date.now() - new Date(iso).getTime()) / 1000);
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.floor(s / 60)} min ago`;
  return `${Math.floor(s / 3600)} h ago`;
}
