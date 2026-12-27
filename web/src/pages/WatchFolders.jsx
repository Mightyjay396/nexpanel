import { FolderSearch, ListChecks, FolderOpen } from "lucide-react";
import { useSearchParams } from "react-router-dom";
import { api, fmt } from "../api";
import ResourcePage, { useLookups } from "../Resource";
import { Card, Go, IconBtn, PageHead, Tabs } from "../ui";
import { GenreMap } from "./GenreMap";
import { WatchLogs } from "./WatchLogs";
import { NAMES } from "./VodAudio";
import { PlexLibrary } from "./PlexLibrary";

const KINDS = [{ value: "movie", label: "Movies" }, { value: "series", label: "Series" }];
const LANGS = [["fr-CA", "Français (Canada)"], ["fr-FR", "Français (France)"], ["en-US", "English (US)"], ["en-GB", "English (UK)"], ["es-ES", "Español (España)"],
  ["es-MX", "Español (México)"], ["pt-BR", "Português (Brasil)"], ["pt-PT", "Português (Portugal)"], ["de-DE", "Deutsch"], ["it-IT", "Italiano"], ["nl-NL", "Nederlands"],
  ["pl-PL", "Polski"], ["ro-RO", "Română"], ["tr-TR", "Türkçe"], ["el-GR", "Ελληνικά"], ["ru-RU", "Русский"], ["ar-SA", "العربية"], ["hi-IN", "हिन्दी"],
  ["ja-JP", "日本語"], ["ko-KR", "한국어"], ["zh-CN", "中文"]].map(([value, label]) => ({ value, label }));
const AUDIO = Object.entries(NAMES).map(([value, label]) => ({ value, label }));
const TABS = [["details", "Details"], ["categories", "Categories"], ["bouquets", "Bouquets"], ["tmdb", "TMDB"], ["files", "Files"]];
const EXTS = ["mp4", "mkv", "avi", "mpg", "flv", "3gp", "m4v", "wmv", "mov", "ts", "webm"].map((v) => ({ value: v, label: v }));
const SOURCES = [{ value: "", label: "Folder on the server" }, { value: "stream", label: "Plex library, played through Plex" }, { value: "path", label: "Plex library, files on this server" }];
const plex = (f) => f.plex_mode === "stream" || f.plex_mode === "path";
const PAGE_TABS = [["folders", "Folders", FolderOpen], ["results", "Results", ListChecks]];
const serverOpts = (l) => (l.servers || []).map((s) => ({ value: s.id, label: s.role === "main" ? `${s.name} (main)` : s.name }));
const catOpts = (l, v) => (l.categories || []).filter((c) => c.kind === (v.kind || "movie")).map((c) => ({ value: c.id, label: c.name }));
const bqOpts = (l) => (l.bouquets || []).map((b) => ({ value: b.id, label: b.name }));
const placement = (r) => (r.category_name ? `Always ${r.category_name}` : `By genre (${r.genres_mapped})${r.fb_category_name ? ` · else ${r.fb_category_name}` : ""}`);

export default function WatchFolders() {
  const [sp, setSp] = useSearchParams();
  const tab = sp.get("tab") === "results" ? "results" : "folders";
  return (
    <div className="space-y-4 rise" data-testid="watch-folders-page">
      <PageHead title="Watch Folders" sub="Video files dropped in these folders are added automatically as movies or series episodes, placed in categories by their TMDB genre" />
      <Card className="p-2"><Tabs testid="wf-tab" value={tab} onChange={(k) => setSp({ tab: k })} tabs={PAGE_TABS} /></Card>
      {tab === "folders" ? <Folders /> : <WatchLogs folderId={Number(sp.get("folder_id")) || 0} />}
    </div>
  );
}

function Folders() {
  const [lk, reloadLk] = useLookups();
  const scan = async (r, ctx) => {
    try { await api(`/admin/watch_folders/${r.id}/scan`, { method: "POST" }); ctx.toast(`Scanning ${r.name}…`); setTimeout(ctx.reload, 4000); } catch (e) { ctx.toast(e.message, "err"); }
  };
  return (
    <ResourcePage compact lookups={lk} testid="watch-folders-list" title="Folders" sub="Scanned on their server; each file's format is read from the file itself, never from its name"
      endpoint="/admin/watch_folders" createLabel="Add watch folder" formTabs={TABS} modalWide
      defaults={{ plex_mode: "", kind: "movie", server_id: 1, use_tmdb: true, scan_minutes: 60, enabled: true, bouquet_ids: [], fb_bouquet_ids: [], language: "", audio_lang: "", audio_split: true,
        extensions: [], check_files: true, delete_missing: false, ignore_no_match: false, fallback_title: true, duplicate_tmdb: false, auto_upgrade: true, auto_subtitles: true, once: false, tvdb_fallback: true }}
      toForm={(r) => ({ ...r, plex_token: "", genre_ready: r.genres_mapped > 0 || r.category_id || r.fb_category_id ? 1 : null })}
      toBody={({ genre_ready, plex_has_token, ...f }) => (plex(f) ? f : { ...f, plex_mode: "" })}
      filters={[{ key: "kind", label: "All types", options: KINDS }]}
      fields={[
        { key: "name", label: "Name", required: true, tab: "details" },
        { key: "plex_mode", label: "Source", type: "select", options: SOURCES, placeholder: undefined, stringValue: true, tab: "details",
          hint: "Plex: its movies and shows are imported with their TMDB ids, seasons and episodes (like XC VM). Through Plex: the server reads each file from Plex, the Plex token is never shown to players. Files on this server: Plex runs on the same disk, the file is played directly (fastest, audio languages split)." },
        { key: "plex_url", label: "Plex address", required: true, placeholder: "http://192.168.1.10:32400", show: plex, tab: "details" },
        { key: "plex_token", label: "Plex token", type: "password", show: plex, tab: "details",
          placeholder: "Saved, type a new one to change it", hint: "Plex Web › a movie › Get Info › View XML: X-Plex-Token in the address; or get it with your Plex account below" },
        { key: "plex_section", label: "Library", required: true, type: "custom", show: plex, tab: "details", render: (v, set) => <PlexLibrary form={v} set={set} /> },
        { key: "kind", label: "Contains", type: "select", options: KINDS, placeholder: undefined, stringValue: true, show: (f) => !plex(f), hint: "Series: files named like Show S01E02 or in Show/Season 1/ folders", tab: "details" },
        { key: "server_id", label: "Server", type: "select", optionsFrom: serverOpts, placeholder: undefined, tab: "details",
          hint: "The server where the files are stored (Plex through Plex: the server that reads them from Plex). It also delivers them to viewers." },
        { key: "path", label: "Folder path", required: true, placeholder: "/home/media/movies", show: (f) => !plex(f), hint: "Absolute path on that server, scanned with sub-folders", tab: "details" },
        { key: "plex_from", label: "Plex folder", placeholder: "/data/media/movies", show: (f) => f.plex_mode === "path", tab: "details", hint: "The library's folder as Plex sees it (empty: the same path)" },
        { key: "plex_to", label: "Same folder on this server", placeholder: "/mnt/media/movies", show: (f) => f.plex_mode === "path", tab: "details", hint: "Where that folder is on the NexPanel server (a Docker Plex often has other paths)" },
        { key: "scan_minutes", label: "Scan every (minutes)", type: "number", tab: "details" },
        { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Scan automatically", tab: "details" },
        { key: "once", label: "Import once", type: "toggle", toggleLabel: "Import this folder now, then stop watching it", hint: "Scanned within a minute, then switched off (turn Enabled back on to watch it again)", tab: "details" },
        { key: "genre_ready", label: "Category mapping", required: true, type: "custom", tab: "categories",
          render: (v, set, l) => <GenreMap form={v} set={set} lookups={l} reloadLookups={reloadLk} /> },
        { key: "category_id", label: "Override category", type: "select", optionsFrom: catOpts, placeholder: "No override (use the genres)", hint: "Every file of this folder goes into this category, genres are ignored", tab: "categories" },
        { key: "audio_split", label: "Audio language categories", type: "toggle", toggleLabel: "Split by audio language", hint: "On: each title goes into the categories of its audio languages (\"Action [FR]\", \"Action [EN]\"), with the rules of Movies › Audio languages. Off: one entry in its category. A movie already added in a language (by any folder) is not added again in that language.", tab: "categories" },
        { key: "audio_lang", label: "Audio language", type: "select", options: AUDIO, placeholder: "Panel setting (Movies › Audio languages)", stringValue: true,
          hint: "Tracks with no language in this folder's files count as this language, so its titles go into that language's categories (\"Action [EN]\"). The language must be ticked in Movies › Audio languages.", tab: "categories" },
        { key: "fb_category_id", label: "Fallback category", type: "select", optionsFrom: catOpts, placeholder: "No fallback", hint: "When no genre of the file has a category, or TMDB finds nothing", tab: "categories" },
        { key: "bouquet_ids", label: "Add to bouquets", type: "multiselect", optionsFrom: bqOpts, hint: "Always, on top of the bouquets of the genres", tab: "bouquets" },
        { key: "fb_bouquet_ids", label: "Fallback bouquets", type: "multiselect", optionsFrom: bqOpts, hint: "When neither this folder nor the genres give a bouquet", tab: "bouquets" },
        { key: "use_tmdb", label: "TMDB", type: "toggle", toggleLabel: "Fill title, poster, plot, year and genres from TMDB", tab: "tmdb" },
        { key: "language", label: "TMDB language", type: "select", options: LANGS, placeholder: "Panel setting (Settings › Integrations)", stringValue: true, hint: "Language of the titles, plots and posters of this folder", tab: "tmdb" },
        { key: "ignore_no_match", label: "No TMDB match", type: "toggle", toggleLabel: "Add the file anyway, with its file name", hint: "Off: the file waits in Results until TMDB finds it", tab: "tmdb" },
        { key: "fallback_title", label: "Folder name", type: "toggle", toggleLabel: "Try the folder name when the file name finds nothing", tab: "tmdb" },
        { key: "tvdb_fallback", label: "TVDB", type: "toggle", toggleLabel: "Series TMDB does not have: use TVDB (Sonarr [tvdbid-N] folders)", show: (f) => f.kind === "series", hint: "A [tmdbid-N] / [tvdbid-N] id in the folder or file name is always used first (Radarr / Sonarr names)", tab: "tmdb" },
        { key: "duplicate_tmdb", label: "Duplicates", type: "toggle", toggleLabel: "Allow the same TMDB movie twice", hint: "Off: a movie (or series) already in the panel is not added again; the existing one is used", tab: "tmdb" },
        { key: "extensions", label: "Allowed extensions", type: "multiselect", options: EXTS, hint: "None selected = every video file", tab: "files" },
        { key: "check_files", label: "Check files", type: "toggle", toggleLabel: "Skip unreadable or incomplete files until they are complete", hint: "The engine reads each new file's headers (real format, complete or still downloading)", tab: "files" },
        { key: "auto_upgrade", label: "Better copies", type: "toggle", toggleLabel: "Replace the file when a bigger copy of the same movie or episode appears", tab: "files" },
        { key: "auto_subtitles", label: "Subtitles", type: "toggle", toggleLabel: "Add the .srt / .vtt files next to each video", tab: "files" },
        { key: "delete_missing", label: "Deleted files", type: "toggle", toggleLabel: "Remove items whose file was deleted", hint: "Never done when the folder looks empty (unmounted disk)", tab: "files" },
      ]}
      columns={[
        { key: "name", label: "Name", render: (r) => <span className="font-medium">{r.name}</span> },
        { key: "server_name", label: "Server", render: (r) => <Go to="/servers" testid={`wf-server-${r.id}`} className="font-mono text-[11px] text-slate-400">{r.server_name}</Go> },
        { key: "path", label: "Path", className: "max-w-[260px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-300" title={r.path} data-testid={`wf-path-${r.id}`}>{plex(r) ? `Plex · ${r.plex_url} · library ${r.plex_section}` : r.path}</span> },
        { key: "kind", label: "Type", render: (r) => <span className="text-[10px] uppercase tracking-wider px-1.5 py-0.5 rounded bg-slate-800 text-slate-300">{r.kind}</span> },
        { key: "category_id", label: "Categories", className: "max-w-[220px] truncate", render: (r) => <span className="text-[11px] text-slate-300" title={placement(r)} data-testid={`wf-categories-${r.id}`}>{placement(r)}</span> },
        { key: "language", label: "Language", render: (r) => <span className="font-mono text-[11px] text-slate-400" data-testid={`wf-language-${r.id}`}>{r.language || "panel"}{r.audio_lang ? ` · audio ${r.audio_lang}` : ""}</span> },
        { key: "item_count", label: "Items", render: (r) => <Go to={r.kind === "movie" ? `/movies?watch_folder_id=${r.id}` : "/series"} testid={`wf-items-${r.id}`} className="font-mono text-blue-300">{r.item_count}</Go> },
        { key: "last_scan", label: "Last scan", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.last_scan)}</span> },
        { key: "last_status", label: "Last scan result", className: "max-w-[260px] truncate", render: (r) => <span title={r.last_status} data-testid={`wf-status-${r.id}`} className={r.last_status.startsWith("Error") ? "text-[11px] text-rose-300" : "text-[11px] text-slate-400"}>{r.last_status || "never scanned"}</span> },
        { key: "problem_count", label: "To check", render: (r) => <Go to={`/watch-folders?tab=results&folder_id=${r.id}`} testid={`wf-problems-${r.id}`} className={r.problem_count ? "font-mono text-amber-300" : "font-mono text-slate-500"}>{r.problem_count}</Go> },
      ]}
      rowActions={(r, ctx) => <IconBtn icon={FolderSearch} title="Scan now" data-testid={`wf-scan-${r.id}`} onClick={() => scan(r, ctx)} />}
    />
  );
}
