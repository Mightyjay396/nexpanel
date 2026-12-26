import { useEffect, useState } from "react";
import { Search, Trash2, X } from "lucide-react";
import { api, fmt } from "../api";
import { DataTable, nextSort, useLookups } from "../Resource";
import { FilterControl, Pager } from "../Filters";
import { Button, Card, Confirm, Go, Input, PageHead, cx, useToast } from "../ui";
import { useUrlTab } from "../urlAction";

const TARGET = { lines: "lines", streams: "streams", movies: "movies", series: "series", categories: "categories", bouquets: "bouquets", packages: "packages",
  resellers: "resellers", reseller: "resellers", proxies: "proxies", epg_sources: "epg", stream: "streams", servers: "servers", servers_: "servers" };
const targetLink = (r) => {
  const p = TARGET[r.target_type];
  if (!p || !r.target_id || r.action === "delete") return null;
  return ["epg", "servers", "bouquets"].includes(p) ? `/${p}` : `/${p}?open=${r.target_id}`;
};

const details = (d) => {
  const s = Object.entries(d || {}).map(([k, v]) => `${k}: ${typeof v === "object" ? JSON.stringify(v) : v}`).join(" · ");
  return s.length > 120 ? s.slice(0, 120) + "…" : s;
};

export const activityCols = [
  { key: "created_at", label: "Time", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.created_at)}</span> },
  { key: "actor_name", label: "By", render: (r) => <span className="font-mono text-blue-300">{r.actor_name || "system"}</span> },
  { key: "action", label: "Action", render: (r) => <span className="text-[11px] font-mono px-1.5 py-0.5 rounded bg-slate-800 text-slate-200">{r.action}</span> },
  { key: "target", label: "Target", render: (r) => <Go to={targetLink(r)} testid={`log-target-${r.id}`} className="text-slate-400">{r.target_type}{r.target_id ? ` #${r.target_id}` : ""}</Go> },
  { key: "details", label: "Details", className: "max-w-[420px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-500" title={JSON.stringify(r.details)}>{details(r.details)}</span> },
  { key: "ip", label: "IP", render: (r) => <span className="font-mono text-slate-500">{r.ip}</span> },
];

export const creditCols = (showReseller, linked = true) => [
  { key: "created_at", label: "Time", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.created_at)}</span> },
  ...(showReseller ? [{ key: "reseller", label: "Reseller", render: (r) => <Go to={linked ? `/resellers?open=${r.reseller_id}` : null} testid={`ledger-reseller-${r.id}`} className="font-mono text-blue-300">{r.reseller}</Go> }] : []),
  { key: "delta", label: "Change", render: (r) => <span className={cx("font-mono font-semibold", Number(r.delta) >= 0 ? "text-emerald-300" : "text-rose-300")}>{Number(r.delta) >= 0 ? "+" : ""}{fmt.credits(r.delta)}</span> },
  { key: "balance_after", label: "Balance", render: (r) => <span className="font-mono">{fmt.credits(r.balance_after)}</span> },
  { key: "reason", label: "Reason", render: (r) => <span className="text-slate-300">{r.reason}</span> },
  { key: "line_username", label: "Line", render: (r) => r.line_id ? <Go to={linked ? `/lines?open=${r.line_id}` : null} testid={`ledger-line-${r.id}`} className="font-mono text-blue-300">{r.line_username || `#${r.line_id}`}</Go> : <span className="text-slate-600">—</span> },
  { key: "actor", label: "By", render: (r) => <span className="font-mono text-[11px] text-slate-500">{r.actor || "system"}</span> },
];
const SPENT = [{ value: "spent", label: "Spent" }, { value: "added", label: "Added" }];
export const creditFilters = (extra = []) => [...extra, { key: "spent", label: "Spent and added", options: SPENT }];

export const connCols = (linked) => [
    { key: "ended_at", label: "Ended", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.ended_at)}</span> },
    { key: "username", label: "Line", render: (r) => <Go to={linked && r.username ? `/lines?open=${r.line_id}` : null} testid={`connlog-line-${r.id}`} className="font-mono text-blue-300">{r.username || `#${r.line_id}`}</Go> },
    { key: "content_name", label: "Watched", render: (r) => <span><span className="text-[10px] uppercase tracking-wider text-slate-500 mr-1.5">{r.kind}</span>
      <Go to={!linked ? null : r.kind === "live" ? `/streams?open=${r.content_id}` : r.kind === "movie" ? `/movies?open=${r.content_id}` : null} testid={`connlog-content-${r.id}`}>{r.content_name}</Go></span> },
    { key: "duration_s", label: "Duration", render: (r) => <span className="font-mono">{fmt.dur(r.duration_s)}</span> },
    { key: "ip", label: "IP", render: (r) => <span><span className="font-mono text-slate-400">{r.ip}</span>{(r.cc || r.isp) && <span className="block text-[10px] text-slate-500" data-testid={`connlog-net-${r.id}`}>{[r.cc, r.isp].filter(Boolean).join(" · ")}</span>}</span> },
    { key: "server_name", label: "Server", render: (r) => <span className="font-mono text-[11px] text-slate-500">{r.server_name || "—"}</span> },
    { key: "reason", label: "End", render: (r) => <span className={cx("text-[11px] font-mono", r.reason === "killed" ? "text-rose-300" : "text-slate-500")}>{r.reason}</span> },
    { key: "ua", label: "Player", className: "max-w-[220px] truncate", render: (r) => <span title={r.ua} className="text-slate-500">{r.ua || "—"}</span> },
];

// Logs > Client logs: refused connection attempts (like XC VM's Client Logs)
export const REASONS = {
  invalid_login: "Wrong login", line_disabled: "Line disabled", line_expired: "Line expired", max_connections: "Too many connections",
  one_ip: "Another IP", max_movies: "Too many movies", ip_locked: "IP lock", ip_blocked: "IP blocked", ip_banned: "IP banned",
  ua_locked: "App lock", empty_ua: "No user agent", isp_locked: "ISP lock", country: "Country", vpn: "VPN / proxy", hosting: "Server IP",
  restream: "Restreaming", format: "Output format", preview: "Preview expired", closed: "Closed by admin", device_locked: "Device lock",
  restricted: "Playlist & API restrictions", content: "Content", other: "Other",
};
const reasonTone = (k) => ["invalid_login", "ip_banned", "ip_blocked"].includes(k) ? "bg-rose-500/15 text-rose-300"
  : ["line_disabled", "line_expired", "max_connections", "one_ip", "max_movies"].includes(k) ? "bg-amber-500/15 text-amber-300" : "bg-slate-800 text-slate-300";
const contentLink = (r) => (r.kind === "live" || r.kind === "timeshift") ? `/streams?open=${r.content_id}` : r.kind === "movie" ? `/movies?open=${r.content_id}` : null;

const clientCols = [
  { key: "last_at", label: "Last try", render: (r) => <span className="font-mono text-slate-400" title={`First: ${fmt.dateTime(r.created_at)}`}>{fmt.dateTime(r.last_at)}</span> },
  { key: "hits", label: "Tries", render: (r) => <span className="font-mono text-slate-300" data-testid={`clientlog-hits-${r.id}`}>{r.hits}</span> },
  { key: "reason", label: "Reason", render: (r) => <span title={r.message} data-testid={`clientlog-reason-${r.id}`} className={cx("text-[11px] font-mono px-1.5 py-0.5 rounded whitespace-nowrap", reasonTone(r.reason))}>{REASONS[r.reason] || r.reason}</span> },
  { key: "username", label: "Line", render: (r) => <Go to={r.line_id ? `/lines?open=${r.line_id}` : null} testid={`clientlog-line-${r.id}`} className="font-mono text-blue-300">{r.username || "—"}</Go> },
  { key: "password", label: "Password", render: (r) => <span className="font-mono text-slate-400" data-testid={`clientlog-pass-${r.id}`}>{r.password || "—"}</span> },
  { key: "url", label: "Asked for", className: "max-w-[360px]", render: (r) => <span className="block truncate"><span className="text-[10px] uppercase tracking-wider text-slate-500 mr-1.5">{r.kind}</span>
    {r.content_name ? <Go to={contentLink(r)} testid={`clientlog-content-${r.id}`}>{r.content_name}</Go> : r.content_id ? <span className="font-mono text-slate-400">#{r.content_id}</span> : null}
    <span className="block font-mono text-[11px] text-slate-500 truncate" title={r.url} data-testid={`clientlog-url-${r.id}`}>{r.url}</span></span> },
  { key: "ip", label: "IP", render: (r) => <span><span className="font-mono text-slate-400" data-testid={`clientlog-ip-${r.id}`}>{r.ip}</span>{r.country && <span className="block text-[10px] text-slate-500">{r.country}</span>}</span> },
  { key: "ua", label: "Player", className: "max-w-[200px] truncate", render: (r) => <span title={r.ua} className="text-slate-500">{r.ua || "—"}</span> },
  { key: "server_name", label: "Server", render: (r) => <span className="font-mono text-[11px] text-slate-500">{r.server_name || "—"}</span> },
];

const TABS = {
  activity: ["Activity", activityCols],
  streams: ["Stream errors", [
    { key: "created_at", label: "Time", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.created_at)}</span> },
    { key: "stream_name", label: "Stream", render: (r) => <Go to={r.stream_name ? `/streams?open=${r.stream_id}` : null} testid={`log-stream-${r.id}`} className="font-medium">{r.stream_name || `#${r.stream_id}`}</Go> },
    { key: "level", label: "Level", render: (r) => <span className={cx("text-[11px] font-mono uppercase", r.level === "error" ? "text-rose-300" : r.level === "warn" ? "text-amber-300" : "text-slate-400")}>{r.level}</span> },
    { key: "server_name", label: "Server", render: (r) => <span className="font-mono text-[11px] text-slate-500">{r.server_name || "—"}</span> },
    { key: "message", label: "Message", className: "max-w-[600px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-300" title={r.message}>{r.message}</span> },
  ]],
  connections: ["Connection history", connCols(true)],
  clients: ["Client logs", clientCols],
  credits: ["Credit ledger", creditCols(true)],
  panel: ["Panel errors", [
    { key: "created_at", label: "Time", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.created_at)}</span> },
    { key: "level", label: "Level", render: (r) => <span className={cx("text-[11px] font-mono uppercase", r.level === "warning" ? "text-amber-300" : "text-rose-300")}>{r.level}</span> },
    { key: "source", label: "Where", render: (r) => <span className="font-mono text-[11px] text-slate-500">{r.source || "—"}</span> },
    { key: "message", label: "Message", className: "max-w-[700px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-300" title={r.message} data-testid={`panel-log-msg-${r.id}`}>{r.message}</span> },
  ]],
};

// one log with XUI filters (dates, user, line, channel, server, action…), search and "Show N entries"
export function LogTable({ base, kind, columns, filters = [], lookups, testid, clearable }) {
  const toast = useToast();
  const [ver, setVer] = useState(0);
  const [ask, setAsk] = useState(false);
  const [busy, setBusy] = useState(false);
  const [q, setQ] = useState("");
  const [fv, setFv] = useState({});
  const [page, setPage] = useState(1);
  const [per, setPer] = useState(50);
  const [sort, setSort] = useState(null);
  const [data, setData] = useState({ rows: [], total: 0 });
  const [loading, setLoading] = useState(true);
  useEffect(() => {
    setLoading(true);
    const query = { q, page, per_page: per, ...(sort ? { sort: sort.key, dir: sort.dir } : {}), ...Object.fromEntries(Object.entries(fv).filter(([, v]) => v)) };
    const t = setTimeout(() => api(`${base}/${kind}`, { query }).then(setData).catch(() => {}).finally(() => setLoading(false)), 200);
    return () => clearTimeout(t);
  }, [base, kind, q, fv, page, per, ver, sort]);
  const set = (x) => { setFv({ ...fv, ...x }); setPage(1); };
  const filtered = !!q || Object.values(fv).some(Boolean);
  // Clear (GitHub #17): the entries the search and filters show, every entry without any
  const clear = async () => {
    setBusy(true);
    try {
      const r = await api(`${base}/${kind}/clear`, { method: "POST", body: { q, ...Object.fromEntries(Object.entries(fv).filter(([, v]) => v)) } });
      toast(`${r.deleted} entr${r.deleted === 1 ? "y" : "ies"} deleted`); setAsk(false); setPage(1); setVer((v) => v + 1);
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <>
      <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
        <div className="relative w-full sm:w-56">
          <Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
          <Input data-testid={`${testid}-search-input`} placeholder="Search…" value={q} onChange={(e) => { setQ(e.target.value); setPage(1); }} className="pl-8" />
        </div>
        {filters.map((f) => <FilterControl key={f.key} f={f} fv={fv} set={set} lookups={lookups} />)}
        {filtered && <Button icon={X} onClick={() => { setQ(""); setFv({}); setPage(1); }} data-testid={`${testid}-clear-btn`}>Clear</Button>}
        {clearable && <Button variant="danger" icon={Trash2} className="ml-auto" disabled={!data.total} onClick={() => setAsk(true)} data-testid={`${testid}-clear-logs-btn`}>
          {filtered ? "Delete these entries" : "Clear logs"}</Button>}
      </div>
      {clearable && <Confirm open={ask} busy={busy} title={filtered ? "Delete these entries" : "Clear the client logs"} onCancel={() => setAsk(false)} onConfirm={clear}
        message={filtered ? `The ${data.total} entr${data.total === 1 ? "y" : "ies"} matching the search and filters are deleted for good. The other entries stay.`
          : `Every entry of Client logs (${data.total}) is deleted for good. New refused connections keep being logged.`} />}
      <DataTable testid={`${testid}-table-${kind}`} rows={data.rows || []} columns={columns} loading={loading} sort={sort} onSort={(k) => { setSort(nextSort(k)); setPage(1); }} />
      <Pager total={data.total || 0} page={page} per={per} setPage={setPage} setPer={setPer} testid={testid} />
    </>
  );
}

const opts = (l) => (l || []).map((x) => ({ value: x, label: x }));
const dates = { key: "dates", type: "dates" };
const lineF = { key: "line_id", type: "lookup", label: "Any line", endpoint: "/admin/lines", labelOf: (r) => r.username };
const streamF = { key: "stream_id", type: "lookup", label: "Any channel", endpoint: "/admin/streams", labelOf: (r) => r.name };
const serverF = { key: "server_id", label: "All servers", options: (l) => (l.servers || []).map((s) => ({ value: s.id, label: s.name })) };
const LEVELS = ["error", "warn", "info"].map((x) => ({ value: x, label: x }));
const KINDS = [["live", "Live"], ["movie", "Movie"], ["series", "Series"], ["timeshift", "Catch-up"], ["api", "Player API"], ["m3u", "Playlist"],
  ["xmltv", "TV guide"], ["mag", "MAG"], ["enigma2", "Enigma2"]].map(([value, label]) => ({ value, label }));

export default function Logs() {
  const [tab, setTab] = useUrlTab("tab", Object.keys(TABS), "activity");
  const [lk] = useLookups();
  const [meta, setMeta] = useState({});
  useEffect(() => { api("/admin/logs/meta").then(setMeta).catch(() => {}); }, []);
  const FILTERS = {
    activity: [{ key: "actor", label: "All users", options: () => opts(meta.actors) }, { key: "action", label: "All actions", options: () => opts(meta.actions) }, dates],
    streams: [streamF, serverF, { key: "level", label: "All levels", options: LEVELS }, dates],
    connections: [lineF, streamF, serverF, dates],
    clients: [{ key: "reason", label: "All reasons", options: Object.entries(REASONS).map(([value, label]) => ({ value, label })) },
      { key: "kind", label: "All requests", options: KINDS }, lineF, serverF, dates],
    credits: [...creditFilters([{ key: "reseller_id", label: "All resellers", options: (l) => (l.resellers || []).map((r) => ({ value: r.id, label: r.name })) }]), dates],
    panel: [{ key: "level", label: "All levels", options: [{ value: "error", label: "error" }, { value: "warning", label: "warning" }, { value: "critical", label: "critical" }] }, dates],
  };
  return (
    <div className="space-y-4 rise" data-testid="logs-page">
      <PageHead title="Logs" sub="Everything admins and resellers do, stream incidents, refused connections, credit movements and the panel's own errors" />
      <Card>
        <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
          {Object.entries(TABS).map(([k, [l]]) => (
            <button key={k} data-testid={`logs-tab-${k}`} onClick={() => setTab(k)}
              className={cx("px-3 h-8 rounded-md text-xs font-medium transition-colors", tab === k ? "bg-blue-600/20 text-blue-200" : "text-slate-400 hover:text-slate-200 hover:bg-white/5")}>{l}</button>
          ))}
        </div>
        <LogTable key={tab} base="/admin/logs" kind={tab} columns={TABS[tab][1]} filters={FILTERS[tab]} lookups={lk} testid="logs" clearable={tab === "clients"} />
      </Card>
    </div>
  );
}
