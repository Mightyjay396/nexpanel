import { useState } from "react";
import { Link } from "react-router-dom";
import { ModuleWidgets } from "../moduleUi";
import { Slot } from "../panelHooks";
import { Activity, ArrowDownLeft, ArrowUpRight, Cpu, MemoryStick, Radio, Users, Store, Gauge, AlertTriangle, TrendingUp, Server, Building2, CalendarClock, KeyRound } from "lucide-react";
import { api, fmt } from "../api";
import { Card, Go, PageHead, Status, cx, usePoll } from "../ui";
import { useAuth } from "../App";
import { can } from "../perms";

// a dashboard tile opens the page behind its number (only when the user may open that page)
const tile = (to) => cx("p-4 h-full relative overflow-hidden group transition-colors", to ? "hover:border-blue-500/40 hover:bg-white/[0.03]" : "hover:border-white/20");
const Tile = ({ to, testid, children }) => (to
  ? <Link to={to} data-testid={`${testid}-link`} className="block h-full rounded-lg focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500/60">{children}</Link>
  : children);

export function Kpi({ label, value, sub, icon: Icon, tone = "slate", testid, to }) {
  const tones = { blue: "text-blue-300", green: "text-emerald-300", red: "text-rose-300", amber: "text-amber-300", slate: "text-slate-100" };
  return (
    <Tile to={to} testid={testid}>
      <Card className={tile(to)}>
        <div className="flex items-center justify-between">
          <span className="text-[11px] font-medium uppercase tracking-wider text-slate-500">{label}</span>
          {Icon && <Icon className="w-4 h-4 text-slate-600 group-hover:text-slate-400 transition-colors" />}
        </div>
        <div data-testid={testid} className={cx("font-mono text-2xl font-bold mt-2 tabular-nums", tones[tone])}>{value}</div>
        {sub && <div className="text-[11px] text-slate-500 mt-0.5 font-mono">{sub}</div>}
      </Card>
    </Tile>
  );
}

function Area({ data, k, color, h = 140 }) {
  if (data.length < 2) return <div style={{ height: h }} className="flex items-center justify-center text-[11px] text-slate-600">Collecting data…</div>;
  const max = Math.max(1, ...data.map((d) => Number(d[k]) || 0)) * 1.15;
  const w = 600;
  const pts = data.map((d, i) => [(i / (data.length - 1)) * w, h - ((Number(d[k]) || 0) / max) * h]);
  const line = pts.map((p, i) => (i ? "L" : "M") + p[0].toFixed(1) + "," + p[1].toFixed(1)).join(" ");
  return (
    <svg viewBox={`0 0 ${w} ${h}`} preserveAspectRatio="none" className="w-full" style={{ height: h }}>
      <defs><linearGradient id={`g-${k}`} x1="0" x2="0" y1="0" y2="1"><stop offset="0" stopColor={color} stopOpacity="0.35" /><stop offset="1" stopColor={color} stopOpacity="0" /></linearGradient></defs>
      {[0.25, 0.5, 0.75].map((y) => <line key={y} x1="0" x2={w} y1={h * y} y2={h * y} stroke="rgba(255,255,255,0.05)" />)}
      <path d={`${line} L${w},${h} L0,${h} Z`} fill={`url(#g-${k})`} />
      <path d={line} fill="none" stroke={color} strokeWidth="2" vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

const Bar = ({ pct, tone }) => (
  <div className="h-1.5 rounded-full bg-slate-800 overflow-hidden mt-2">
    <div className={cx("h-full rounded-full transition-[width] duration-700", pct > 85 ? "bg-rose-500" : pct > 65 ? "bg-amber-500" : tone)} style={{ width: `${Math.min(100, pct)}%` }} />
  </div>
);

const pct = (u, t) => (t ? (100 * u) / t : 0);
const upFor = (s) => { if (!s) return "—"; const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600); return d ? `${d}d ${h}h` : `${h}h ${Math.floor((s % 3600) / 60)}m`; };

// every disk of the server when it has several (Disk above: all of them together)
function Disks({ s, l }) {
  if ((l.disks || []).length < 2) return null;
  return (
    <div className="space-y-1.5 pl-2 border-l border-white/10" data-testid={`dash-server-disks-${s.id}`}>
      {l.disks.map((d, i) => {
        const v = pct(d.used, d.total);
        return (
          <div key={d.path} data-testid={`dash-server-disk-${s.id}-${i}`}>
            <div className="flex justify-between gap-2 text-[10px]">
              <span className="font-mono text-slate-500 truncate" title={`${d.path} (${d.fs})`}>{d.path}</span>
              <span className="font-mono text-slate-400 whitespace-nowrap">{v.toFixed(0)}% <span className="text-slate-600">· {fmt.bytes(d.used)} / {fmt.bytes(d.total)}</span></span>
            </div>
            <Bar pct={v} tone="bg-purple-500/70" />
          </div>
        );
      })}
    </div>
  );
}

function ServerCard({ s }) {
  const l = s.live;
  const mem = l ? pct(l.mem_used, l.mem_total) : 0;
  const disk = l ? pct(l.disk_used, l.disk_total) : 0;
  return (
    <Card className="p-4 space-y-3" data-testid={`dash-server-${s.id}`}>
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0">
          <Go to="/servers" testid={`dash-server-link-${s.id}`} className="font-mono text-sm font-semibold truncate block">{s.name}</Go>
          <div className="text-[10px] font-mono text-slate-500 truncate">{s.role === "main" ? "main" : "load balancer"}{s.ip ? ` · ${s.ip}:${s.http_port}` : ""}{s.domain && s.ssl_status === "active" ? ` · ${s.domain}` : ""}</div>
        </div>
        <Status value={l ? "online" : s.status === "installing" ? "installing" : "offline"} testid={`dash-server-status-${s.id}`} />
      </div>
      {l ? (
        <>
          <div className="grid grid-cols-4 gap-2 text-center">
            <div><Go to={`/connections?node=${s.id}`} testid={`dash-server-viewers-${s.id}`} className="block font-mono text-base font-bold text-blue-300">{l.clients ?? 0}</Go><div className="text-[10px] uppercase tracking-wider text-slate-500">viewers{s.max_clients ? ` /${s.max_clients}` : ""}</div></div>
            <div><div className="font-mono text-base font-bold text-purple-300" data-testid={`dash-server-in-${s.id}`}>{fmt.mbps(l.net_in_mbps)}</div><div className="text-[10px] uppercase tracking-wider text-slate-500">in</div></div>
            <div><div className="font-mono text-base font-bold text-emerald-300" data-testid={`dash-server-out-${s.id}`}>{fmt.mbps(l.net_out_mbps ?? l.out_mbps)}</div><div className="text-[10px] uppercase tracking-wider text-slate-500">out</div></div>
            <div><div className="font-mono text-base font-bold text-slate-100" data-testid={`dash-server-channels-${s.id}`}>{l.streams_online ?? 0}<span className="text-slate-600 text-sm">/{s.assigned}</span></div><div className="text-[10px] uppercase tracking-wider text-slate-500">channels on</div></div>
          </div>
          {[["CPU", l.cpu ?? 0, `${l.cores || "?"} cores · load ${l.load || "—"}`, "bg-blue-500"], ["RAM", mem, `${fmt.bytes(l.mem_used)} / ${fmt.bytes(l.mem_total)}`, "bg-emerald-500"],
            ["Disk", disk, `${fmt.bytes(l.disk_used)} / ${fmt.bytes(l.disk_total)}`, "bg-purple-500"]].map(([k, v, sub, tone]) => (
            <div key={k} data-testid={`dash-server-${k.toLowerCase()}-${s.id}`}>
              <div className="flex justify-between text-[11px]"><span className="text-slate-400">{k === "Disk" && (l.disks || []).length > 1 ? `Disks (${l.disks.length})` : k}</span><span className="font-mono text-slate-300">{Number(v).toFixed(0)}% <span className="text-slate-500">· {sub}</span></span></div>
              <Bar pct={v} tone={tone} />
            </div>
          ))}
          <Disks s={s} l={l} />
          {l.archive && (l.archive.recording > 0 || l.archive.bytes > 0 || l.archive.paused) && (
            <div data-testid={`dash-server-timeshift-${s.id}`} className={cx("text-[11px] rounded-md px-2.5 py-1.5 border", l.archive.paused ? "border-red-500/40 bg-red-500/10 text-red-200" : "border-white/5 bg-white/[0.02] text-slate-400")}>
              {l.archive.paused
                ? <>Timeshift recording stopped: disk {l.archive.used_pct}% full (limit {l.archive.limit_pct}%). Free some space, it resumes by itself.</>
                : <>Timeshift: {l.archive.recording} channel{l.archive.recording === 1 ? "" : "s"} recording · {fmt.bytes(l.archive.bytes)} kept</>}
            </div>
          )}
          <div className="flex justify-between text-[10px] font-mono text-slate-500 border-t border-white/5 pt-2">
            <span>up {upFor(l.uptime_s)}</span><span title={l.version && l.version !== l.release ? `Streaming engine ${l.version} (unchanged since that version)` : undefined} data-testid={`dash-server-${s.id}-version`}>v{l.release || l.version || "?"}</span>
          </div>
        </>
      ) : <p className="text-[11px] text-slate-500">Not reporting{s.last_seen ? ` since ${fmt.dateTime(s.last_seen)}` : ""}.</p>}
    </Card>
  );
}

const REFUSED = { refused: "token refused", gone: "link not found", no_key: "missing ClearKey" };

/* ClearKey channels down because the provider refuses them (expired token, removed link) or a key is missing */
function ClearKeyDown({ list }) {
  if (!list.length) return null;
  return (
    <Card className="p-4 border-amber-500/30" data-testid="dash-clearkey-down">
      <div className="flex items-center justify-between mb-2 gap-2">
        <h3 className="font-mono text-sm font-semibold flex items-center gap-2"><KeyRound className="w-4 h-4 text-amber-300" />ClearKey channels refused by the provider
          <span className="font-mono text-[11px] px-1.5 py-0.5 rounded bg-amber-500/15 text-amber-300" data-testid="dash-clearkey-down-count">{list.length}</span></h3>
        <span className="text-[11px] text-slate-500 hidden sm:inline">Usually an expired token in the source address: update the source or the keys</span>
      </div>
      <div className="grid md:grid-cols-2 gap-x-6">
        {list.slice(0, 12).map(([id, v]) => {
          const code = (/HTTP (\d{3})/.exec(v.error || "") || [])[1];
          return (
            <div key={id} className="flex items-center justify-between gap-3 py-1.5 border-b border-white/5 text-xs" data-testid={`dash-clearkey-down-${id}`}>
              <Go to={`/streams?open=${id}`} testid={`dash-clearkey-down-link-${id}`} className="truncate">{v.name}</Go>
              <span className="flex items-center gap-2 shrink-0 font-mono text-[11px]">
                <span className={v.fail_kind === "no_key" ? "text-rose-300" : "text-amber-300"} data-testid={`dash-clearkey-down-why-${id}`}>{REFUSED[v.fail_kind]}{code ? ` · ${code}` : ""}</span>
                <span className="text-slate-500" title={v.failing_since ? fmt.dateTime(v.failing_since * 1000) : ""} data-testid={`dash-clearkey-down-since-${id}`}>{v.failing_since ? fmt.dur(Date.now() / 1000 - v.failing_since) : "—"}</span>
              </span>
            </div>
          );
        })}
      </div>
      {list.length > 12 && <div className="text-[11px] text-slate-500 mt-2" data-testid="dash-clearkey-down-more">and {list.length - 12} more in <Link to="/streams" className="text-blue-400 hover:underline">Live Streams</Link></div>}
    </Card>
  );
}

export default function Dashboard() {
  const { user } = useAuth();
  const go = (perm, to) => (can(user, perm) ? to : undefined);
  const [d, setD] = useState(null);
  const [st, setSt] = useState({});
  usePoll(() => {
    api("/admin/dashboard").then(setD).catch(() => {});
    api("/admin/stream_status").then(setSt).catch(() => {});
  }, 3000);
  if (!d) return <div className="text-xs text-slate-500 font-mono" data-testid="dashboard-loading">Loading…</div>;
  const s = d.system || {};
  const c = d.counts || {};
  const memPct = s.mem_total ? (s.mem_used / s.mem_total) * 100 : 0;
  const problems = Object.entries(st).filter(([, v]) => v.status !== "online").slice(0, 8);
  const refused = Object.entries(st).filter(([, v]) => v.status === "down" && v.drm && ["refused", "gone", "no_key"].includes(v.fail_kind))
    .sort((a, b) => (a[1].failing_since || 0) - (b[1].failing_since || 0));
  const busiest = Object.entries(st).sort((a, b) => b[1].viewers - a[1].viewers).slice(0, 6);
  return (
    <div className="space-y-5 rise" data-testid="admin-dashboard">
      <PageHead title="Dashboard" sub="Live overview — refreshes every 3 seconds">
        <Status value={s.engine_up ? "online" : "down"} label={s.engine_up ? "Streaming engine up" : "Streaming engine down"} testid="engine-status" />
      </PageHead>
      <Slot name="dashboard.top" ctx={{ data: d, streams: st }} />

      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        <Kpi testid="kpi-connections" to={go("connections", "/connections")} label="Active connections" value={s.connections ?? 0} sub={d.online ? `${d.online.lines} online lines (${d.online.clients} clients · ${d.online.restreamers} restreamers) · ${d.online.live} live · ${d.online.vod} VOD` : `${d.live_viewers} live viewers`} icon={Activity} tone="blue" />
        <Kpi testid="kpi-bandwidth" to={go("servers", "/servers")} label="Bandwidth · all servers" value={<span>{fmt.mbps(s.all_out_mbps ?? s.net_out_mbps)} <span className="text-xs text-slate-500">out</span></span>}
          sub={<span data-testid="kpi-bandwidth-in">in {fmt.mbps(s.all_in_mbps ?? s.net_in_mbps)} · {(d.server_list || []).filter((x) => x.live).length} server(s) reporting</span>} icon={ArrowUpRight} tone="green" />
        <Tile to={go("servers", "/servers")} testid="kpi-cpu">
          <Card className={tile(go("servers", "/servers"))}>
            <div className="flex items-center justify-between"><span className="text-[11px] font-medium uppercase tracking-wider text-slate-500">CPU</span><Cpu className="w-4 h-4 text-slate-600" /></div>
            <div data-testid="kpi-cpu" className="font-mono text-2xl font-bold mt-2 tabular-nums">{(s.cpu ?? 0).toFixed(1)}%</div>
            <Bar pct={s.cpu || 0} tone="bg-blue-500" />
            <div className="text-[11px] text-slate-500 mt-1 font-mono">load {s.load} · {s.cores} cores</div>
          </Card>
        </Tile>
        <Tile to={go("servers", "/servers")} testid="kpi-memory">
          <Card className={tile(go("servers", "/servers"))}>
            <div className="flex items-center justify-between"><span className="text-[11px] font-medium uppercase tracking-wider text-slate-500">Memory</span><MemoryStick className="w-4 h-4 text-slate-600" /></div>
            <div data-testid="kpi-memory" className="font-mono text-2xl font-bold mt-2 tabular-nums">{memPct.toFixed(0)}%</div>
            <Bar pct={memPct} tone="bg-emerald-500" />
            <div className="text-[11px] text-slate-500 mt-1 font-mono">{fmt.bytes(s.mem_used)} / {fmt.bytes(s.mem_total)}</div>
          </Card>
        </Tile>
      </div>

      <div className="grid grid-cols-2 lg:grid-cols-6 gap-3">
        <Kpi testid="kpi-streams-online" to={go("streams", "/streams?state=online")} label="Streams online" value={d.streams_online} tone="green" icon={Radio} />
        <Kpi testid="kpi-streams-down" to={go("streams", "/streams?state=down")} label="Streams down" value={d.streams_down} tone={d.streams_down ? "red" : "slate"} icon={AlertTriangle} />
        <Kpi testid="kpi-streams-total" to={go("streams", "/streams")} label="Live channels" value={c.streams} sub={`${c.streams_enabled} enabled`} icon={Gauge} />
        <Kpi testid="kpi-lines-active" to={go("lines", "/lines?status=active")} label="Active lines" value={c.lines_active} sub={`${c.lines_trial} trials · ${c.lines_expired} expired`} icon={Users} tone="blue" />
        <Kpi testid="kpi-resellers" to={go("resellers", "/resellers")} label="Resellers" value={c.resellers} sub={`${fmt.credits(c.credits_total)} credits held`} icon={Store} />
        <Kpi testid="kpi-vod" to={go("movies", "/movies")} label="VOD library" value={c.movies + c.series} sub={`${c.movies} movies · ${c.episodes} episodes`} icon={TrendingUp} />
      </div>

      <div className="space-y-2">
        <div className="flex items-center justify-between"><h2 className="font-mono text-sm font-semibold flex items-center gap-2"><Server className="w-4 h-4 text-slate-500" />Servers</h2>
          <Link to="/servers" className="text-[11px] text-blue-400 hover:underline" data-testid="dashboard-servers-link">Manage servers</Link></div>
        {(d.server_list || []).filter((sv) => sv.live?.archive?.paused).map((sv) => (
          <div key={sv.id} data-testid={`dash-timeshift-alert-${sv.id}`} className="mb-3 flex items-center gap-2 rounded-md border border-red-500/40 bg-red-500/10 px-3 py-2 text-xs text-red-200">
            <AlertTriangle className="w-4 h-4 shrink-0" />{sv.name}: timeshift recording stopped, disk {sv.live.archive.used_pct}% full.
          </div>
        ))}
        <div className="grid md:grid-cols-2 xl:grid-cols-3 gap-3">{(d.server_list || []).map((sv) => <ServerCard key={sv.id} s={sv} />)}</div>
      </div>

      <ClearKeyDown list={refused} />

      <div className="grid md:grid-cols-2 gap-3">
        <Card className="p-4" data-testid="dash-providers">
          <div className="flex items-center justify-between mb-2"><h3 className="font-mono text-sm font-semibold flex items-center gap-2"><Building2 className="w-4 h-4 text-slate-500" />Providers</h3>
            <Link to="/providers" className="text-[11px] text-blue-400 hover:underline" data-testid="dashboard-providers-link">All providers</Link></div>
          {(d.providers || []).length === 0 && <p className="text-[11px] text-slate-500 py-2">No provider account yet.</p>}
          {(d.providers || []).map((p) => {
            const days = p.expires_at ? Math.ceil((new Date(p.expires_at) - Date.now()) / 86400000) : null;
            return (
              <div key={p.id} className="flex items-center justify-between py-1.5 border-b border-white/5 last:border-0 text-xs" data-testid={`dash-provider-${p.id}`}>
                <span className="truncate pr-2">{p.name} <span className="text-slate-500">· {p.channels} ch</span></span>
                <span className="flex items-center gap-3 shrink-0 font-mono text-[11px]">
                  <span className={p.max_connections && p.active_cons >= p.max_connections ? "text-rose-300" : "text-slate-300"}>{p.active_cons ?? "—"}/{p.max_connections ?? "—"}</span>
                  <span className={days !== null && days <= 7 ? "text-amber-300" : "text-slate-500"}>{days === null ? "no expiry" : days < 0 ? "expired" : `${days}d left`}</span>
                  {(p.status || "").startsWith("Error") && <span className="text-rose-300">error</span>}
                </span>
              </div>
            );
          })}
        </Card>
        <Card className="p-4" data-testid="dash-epg">
          <div className="flex items-center justify-between mb-2"><h3 className="font-mono text-sm font-semibold flex items-center gap-2"><CalendarClock className="w-4 h-4 text-slate-500" />TV guide coverage</h3>
            <Link to="/epg" className="text-[11px] text-blue-400 hover:underline" data-testid="dashboard-epg-link">TV Guide</Link></div>
          <div className="font-mono text-2xl font-bold" data-testid="dash-epg-coverage">{Math.round(pct(d.epg?.with_guide || 0, d.epg?.total || 0))}%</div>
          <Bar pct={pct(d.epg?.with_guide || 0, d.epg?.total || 0)} tone="bg-blue-500" />
          <div className="text-[11px] text-slate-500 mt-1 font-mono">{d.epg?.with_guide || 0} of {d.epg?.total || 0} channels have a guide{d.epg?.review ? <> · <Link to="/epg?tab=review" className="text-amber-300 hover:underline" data-testid="dash-epg-review">{d.epg.review} to review</Link></> : null}</div>
        </Card>
      </div>

      <div className="grid lg:grid-cols-3 gap-3">
        <Card className="lg:col-span-2 p-4">
          <div className="flex items-center justify-between mb-3">
            <h3 className="font-mono text-sm font-semibold">Bandwidth out · all servers <span className="text-slate-500 font-normal">(Mb/s, last 5 min)</span></h3>
            <span className="font-mono text-xs text-emerald-300" data-testid="dash-all-out">{fmt.mbps(s.all_out_mbps ?? s.net_out_mbps)}</span>
          </div>
          <Area data={d.history || []} k="all_out" color="#10b981" />
          <div className="flex items-center justify-between mt-4 mb-2">
            <h3 className="font-mono text-sm font-semibold flex items-center gap-1.5"><ArrowDownLeft className="w-3.5 h-3.5 text-purple-300" />Bandwidth in · all servers</h3>
            <span className="font-mono text-xs text-purple-300" data-testid="dash-all-in">{fmt.mbps(s.all_in_mbps ?? s.net_in_mbps)}</span>
          </div>
          <Area data={d.history || []} k="all_in" color="#a855f7" h={90} />
          <div className="flex items-center justify-between mt-4 mb-2">
            <h3 className="font-mono text-sm font-semibold">Connections</h3>
            <span className="font-mono text-xs text-blue-300">{s.connections ?? 0}</span>
          </div>
          <Area data={d.history || []} k="conns" color="#3b82f6" h={90} />
        </Card>
        <div className="space-y-3">
          <Card className="p-4">
            <div className="flex items-center justify-between mb-2"><h3 className="font-mono text-sm font-semibold">Busiest channels</h3><Link to="/streams" className="text-[11px] text-blue-400 hover:underline" data-testid="dashboard-streams-link">All streams</Link></div>
            {busiest.length === 0 && <p className="text-[11px] text-slate-500 py-2">No channel is running. Channels start when a viewer connects.</p>}
            {busiest.map(([id, v]) => (
              <div key={id} className="flex items-center justify-between py-1.5 border-b border-white/5 last:border-0">
                <Go to={`/streams?open=${id}`} testid={`busiest-${id}`} className="text-xs truncate pr-2">{v.name}</Go>
                <span className="flex items-center gap-2 shrink-0"><span className="font-mono text-[11px] text-slate-400">{fmt.kbps(v.bps)}</span><span className="font-mono text-xs text-blue-300 w-8 text-right">{v.viewers}</span></span>
              </div>
            ))}
          </Card>
          <Card className="p-4">
            <h3 className="font-mono text-sm font-semibold mb-2">Needs attention</h3>
            {problems.length === 0 && <p className="text-[11px] text-slate-500 py-2" data-testid="no-problems">All running channels are healthy.</p>}
            {problems.map(([id, v]) => (
              <div key={id} className="py-1.5 border-b border-white/5 last:border-0">
                <div className="flex items-center justify-between gap-2"><Go to={`/streams?open=${id}`} testid={`problem-${id}`} className="text-xs truncate">{v.name}</Go><Status value={v.status} /></div>
                {v.error && <div className="text-[10px] font-mono text-rose-300/80 truncate mt-0.5">{v.error}</div>}
              </div>
            ))}
          </Card>
        </div>
      </div>

      <Card className="p-4">
        <h3 className="font-mono text-sm font-semibold mb-3">Most watched · last 7 days</h3>
        {(c.top || []).length === 0 ? <p className="text-[11px] text-slate-500">No views yet.</p> : (
          <div className="grid sm:grid-cols-2 lg:grid-cols-4 gap-2">
            {c.top.map((t, i) => (
              <div key={t.kind + t.content_id} className="flex items-center gap-3 rounded-md bg-side border border-white/5 px-3 py-2">
                <span className="font-mono text-xs text-slate-600 w-4">{i + 1}</span>
                <div className="min-w-0 flex-1"><Go to={t.kind === "live" ? `/streams?open=${t.content_id}` : t.kind === "movie" ? `/movies?open=${t.content_id}` : null} testid={`top-${t.kind}-${t.content_id}`} className="block text-xs truncate">{t.name}</Go><div className="text-[10px] uppercase tracking-wider text-slate-500">{t.kind}</div></div>
                <span className="font-mono text-xs text-blue-300">{t.views}</span>
              </div>
            ))}
          </div>
        )}
      </Card>
      <ModuleWidgets />
      <Slot name="dashboard.bottom" ctx={{ data: d, streams: st }} />
    </div>
  );
}
