import { useState } from "react";
import { Search, Unplug, X } from "lucide-react";
import { api, fmt } from "../api";
import { DataTable, useRowSort } from "../Resource";
import { Button, Card, Confirm, Go, IconBtn, Input, PageHead, cx, useToast, usePoll } from "../ui";
import { FilterControl, Pager, useUrlList } from "../Filters";
import { useLookups } from "../Resource";

const regionNames = new Intl.DisplayNames(["en"], { type: "region" });
export const countryName = (c) => { try { return regionNames.of(c) || c; } catch { return c; } };

// GeoIP of the viewer's real address (the main sees it, anti-block proxies pass it on)
export function GeoBadge({ r }) {
  if (!r.cc) return null;
  return <span title={`${countryName(r.cc)}${r.isp ? ` · ${r.isp}` : ""}`} data-testid={`conn-geo-${r.conn_id}`}
    className="text-[10px] font-mono font-semibold px-1.5 h-[18px] inline-flex items-center rounded border border-blue-500/30 bg-blue-500/10 text-blue-200">{r.cc}</span>;
}

const contentLink = (r) => (r.type === "live" ? `/streams?open=${r.content_id}` : r.type === "movie" ? `/movies?open=${r.content_id}` : `/series?q=${encodeURIComponent((r.content_name || "").replace(/ S\d+E\d+$/, ""))}`);

// like XUI: a square in front of the viewer, green when it receives the whole channel in time, orange, red very poor
export function Quality({ r }) {
  const v = r.quality;
  if (v == null) return <span className="w-2.5 h-2.5 rounded-[3px] border border-white/15 shrink-0" title="Connection quality: not measured yet (measured on live channels, after about 15 seconds)" data-testid={`conn-quality-${r.conn_id}`} />;
  const c = v >= 90 ? "bg-emerald-400" : v >= 60 ? "bg-amber-400" : "bg-rose-500";
  return <span className={cx("w-2.5 h-2.5 rounded-[3px] shrink-0", c)} data-testid={`conn-quality-${r.conn_id}`} data-quality={v}
    title={`Connection quality ${v}%: ${v >= 90 ? "good" : v >= 60 ? "average" : "very poor"} (share of the channel it receives in time)`} />;
}

const connKind = (r) => (r.is_restreamer ? "Restreamer" : { mag: "MAG", enigma2: "Enigma2", trial: "Trial" }[r.line_type] || "Client");

export default function Connections({ admin }) {
  const toast = useToast();
  const [rows, setRows] = useState([]);
  const [kill, setKill] = useState(null);
  const [loading, setLoading] = useState(true);
  const [lk] = useLookups(!!admin);
  const load = () => api(admin ? "/admin/connections" : "/reseller/connections").then(setRows).catch(() => {}).finally(() => setLoading(false));
  usePoll(load, 3000);
  // kept in the address: a refresh keeps the search and filters (Servers > viewers opens it on that server)
  const { q, setQ, fv, setFv, page, setPage, per, setPer } = useUrlList(["line_id", "content", "node", "cc", "who", "line_type"]);
  // XUI filters: line, channel, server, connection type (direct / MAG / Enigma2 / trial)
  const keyed = rows.map((r) => ({ ...r, content_key: `${r.type}:${r.content_id}`, cc_key: r.cc || "-" }));
  const uniq = (k, l) => [...new Map(keyed.map((r) => [String(r[k]), l(r)])).entries()].sort((a, b) => a[1].localeCompare(b[1])).map(([value, label]) => ({ value, label }));
  const filters = [
    { key: "line_id", label: "All lines", options: () => uniq("line_id", (r) => r.username || `#${r.line_id}`) },
    { key: "content", label: "All content", w: "w-48", options: () => uniq("content_key", (r) => `${r.type === "live" ? "" : r.type + ": "}${r.content_name}`) },
    ...(admin ? [{ key: "node", label: "All servers", options: (l) => (l.servers || []).map((s) => ({ value: String(s.id), label: s.name })) }] : []),
    { key: "cc", label: "All countries", options: () => uniq("cc_key", (r) => (r.cc ? `${r.cc} · ${countryName(r.cc)}` : "Unknown")) },
    { key: "who", label: "Clients and restreamers", options: [{ value: "client", label: "Clients only" }, { value: "restreamer", label: "Restreamers only" }] },
    { key: "line_type", label: "All connections", options: [["direct", "Direct"], ["mag", "MAG devices"], ["enigma2", "Enigma2 devices"], ["trial", "Trial"]].map(([value, label]) => ({ value, label })) },
  ];
  const shown = keyed.filter((r) => (!q || [r.username, r.content_name, r.ip, r.ua, r.cc, r.cc && countryName(r.cc)].join(" ").toLowerCase().includes(q.toLowerCase()))
    && (!fv.line_id || String(r.line_id) === fv.line_id) && (!fv.content || r.content_key === fv.content)
    && (!fv.node || String(r.node || 1) === fv.node) && (!fv.line_type || r.line_type === fv.line_type) && (!fv.who || (fv.who === "restreamer") === !!r.is_restreamer) && (!fv.cc || r.cc_key === fv.cc));
  const doKill = async () => {
    try { await api(`/admin/connections/${encodeURIComponent(kill.conn_id)}`, { method: "DELETE" }); toast("Connection closed"); load(); } catch (e) { toast(e.message, "err"); }
    setKill(null);
  };
  const cols = [
    { key: "username", label: "Line", render: (r) => <span className="inline-flex items-center gap-1.5"><Quality r={r} /><Go to={`/lines?open=${r.line_id}&q=${encodeURIComponent(r.username || "")}`} testid={`conn-line-${r.conn_id}`} className="font-mono text-blue-300">{r.username}</Go>
      {r.is_restreamer && <span className="px-1.5 py-0.5 rounded border border-cyan-500/30 bg-cyan-500/10 text-[10px] font-medium text-cyan-300" data-testid={`conn-restreamer-${r.conn_id}`}>Restreamer</span>}</span> },
    { key: "is_restreamer", label: "Type", sortValue: connKind, render: (r) => <span className="text-[11px] text-slate-400" data-testid={`conn-kind-${r.conn_id}`}>{connKind(r)}</span> },
    { key: "content_name", label: "Watching", sortValue: (r) => `${r.type} ${r.content_name || ""}`, render: (r) => <span><span className="text-[10px] uppercase tracking-wider text-slate-500 mr-1.5">{r.type}</span>
      {admin ? <Go to={contentLink(r)} testid={`conn-content-${r.conn_id}`}>{r.content_name}</Go> : r.content_name}</span> },
    ...(admin ? [{ key: "node", label: "Server", sortValue: (r) => (lk.servers || []).find((s) => String(s.id) === String(r.node || 1))?.name || "Main server", render: (r) => <button type="button" title="Only the viewers of this server" onClick={(e) => { e.stopPropagation(); setFv({ ...fv, node: String(r.node || 1) }); setPage(1); }} data-testid={`conn-server-${r.conn_id}`}
      className="font-mono text-[11px] text-slate-400 hover:text-blue-200 hover:underline underline-offset-2 decoration-dotted transition-colors">{(lk.servers || []).find((s) => String(s.id) === String(r.node || 1))?.name || "Main server"}</button> }] : []),
    { key: "fmt", label: "Format", render: (r) => <span className="font-mono uppercase text-[11px] text-slate-400">{r.fmt}</span> },
    { key: "ip", label: "IP", render: (r) => <span><span className="inline-flex items-center gap-1.5"><span className="font-mono" data-testid={`conn-ip-${r.conn_id}`}>{r.ip}</span><GeoBadge r={r} /></span>
      {r.isp && <span className="block text-[10px] text-slate-500" data-testid={`conn-net-${r.conn_id}`}>{r.isp}</span>}</span> },
    { key: "ua", label: "Player", className: "max-w-[260px] truncate", render: (r) => <span title={r.ua} className="text-slate-400">{r.ua || "—"}</span> },
    { key: "duration", label: "Duration", render: (r) => <span className="font-mono">{fmt.dur(r.duration)}</span> },
  ];
  const [sorted, sortP] = useRowSort(shown, cols);
  const pageRows = sorted.slice((page - 1) * per, page * per);
  return (
    <div className="space-y-4 rise" data-testid="connections-page">
      <PageHead title={admin ? "Live Connections" : "Connections"} sub={`${rows.length} active · refreshes every 3 seconds`} />
      <Card>
        <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
          <div className="relative w-full sm:w-64">
            <Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
            <Input data-testid="connections-search-input" placeholder="Search line, channel, IP, country, player…" value={q} onChange={(e) => { setQ(e.target.value); setPage(1); }} className="pl-8" />
          </div>
          {filters.map((f) => <FilterControl key={f.key} f={f} fv={fv} lookups={lk} set={(x) => { setFv({ ...fv, ...x }); setPage(1); }} />)}
          {(q || Object.values(fv).some(Boolean)) && <Button icon={X} onClick={() => { setQ(""); setFv({}); setPage(1); }} data-testid="connections-clear-btn">Clear</Button>}
        </div>
        <DataTable testid="connections-table" rows={pageRows.map((r) => ({ ...r, id: r.conn_id }))} columns={cols} loading={loading} {...sortP}
          rowActions={admin ? (r) => <IconBtn icon={Unplug} tone="danger" title="Disconnect" data-testid={`kill-conn-${r.conn_id}`} onClick={() => setKill(r)} /> : undefined} />
        <Pager total={shown.length} page={page} per={per} setPage={setPage} setPer={setPer} testid="connections" />
      </Card>
      <Confirm open={!!kill} title="Disconnect viewer" message={`Close the connection of "${kill?.username}" watching ${kill?.content_name}?`} onCancel={() => setKill(null)} onConfirm={doKill} />
    </div>
  );
}
