import { useEffect, useRef, useState } from "react";
import { Server, Plus, RefreshCw, Settings2, Lock, LockOpen, ScrollText, Download, Pencil, Trash2, Wrench, Globe, ShieldCheck, Shield, Power, RotateCw, Package, Unplug, Hammer, KeyRound, Terminal, Users, Activity, Cpu, MemoryStick, Boxes, Zap, Copy, Clock, ChevronDown } from "lucide-react";
import { api, fmt } from "../api";
import { ViewersCount } from "../ViewersModal";
import { Button, Card, Confirm, CopyBtn, Field, IconBtn, Input, Modal, PageHead, Select, Status, Tabs, Toggle, Textarea, cx, usePoll, useToast } from "../ui";
import { useUrlAction } from "../urlAction";
import { ServerDomains, hostOf, renewInfo } from "./Domains";

const pct = (u, t) => (t ? Math.round((100 * u) / t) : 0);
const online = (s) => !!s.live;
// "waiting": added with the one-line command, not run on the server yet
const srvStatus = (s) => (["installing", "failed", "waiting"].includes(s.status) ? s.status : online(s) ? "online" : "offline");

// gauge colour: under 70 % fine, 70-90 % watch, over 90 % critical
const level = (p) => (p > 90 ? "rose" : p >= 70 ? "amber" : "emerald");
const BAR = { emerald: "bg-emerald-500", amber: "bg-amber-500", rose: "bg-rose-500" };
const VAL = { emerald: "text-slate-100", amber: "text-amber-300", rose: "text-rose-300" };

// gauge: a percentage (bar), null (empty bar: no data) or undefined (no bar)
function Meter({ label, icon: Icon, value, sub, gauge, testid }) {
  const g = typeof gauge === "number" && !Number.isNaN(gauge) ? Math.max(0, Math.min(100, gauge)) : null;
  const t = g === null ? null : level(g);
  return (
    <div className="min-w-0 flex flex-col rounded-lg p-2.5 bg-slate-900/60 border border-white/[0.06] hover:border-white/[0.14] transition-colors" data-testid={testid}>
      <div className="flex items-center gap-1.5 text-[10px] uppercase tracking-wider font-medium text-slate-500 whitespace-nowrap">{Icon && <Icon className="w-3 h-3 shrink-0" />}<span className="truncate">{label}</span></div>
      <div className={cx("mt-1 font-mono text-sm font-semibold truncate", value === "—" ? "text-slate-600" : t ? VAL[t] : "text-slate-100")}>{value}</div>
      <div className={cx("mt-1.5 h-1 rounded-full bg-slate-800 overflow-hidden", gauge === undefined && "invisible")}>
        {g !== null && <div className={cx("h-full rounded-full transition-[width] duration-500", BAR[t])} style={{ width: `${Math.max(g, 2)}%` }} />}
      </div>
      <div className="mt-1 text-[10px] font-mono text-slate-500 truncate" title={sub || undefined}>{sub || "\u00a0"}</div>
    </div>
  );
}

function copyLabel(c) {
  if (!c.ready) return ["Waiting", "first copy not received yet"];
  const ago = c.checked ? `checked ${fmt.dur(Math.max(0, Math.floor(Date.now() / 1000 - c.checked)))} ago` : "first check soon";
  if (c.checked && !c.ok) return ["Refreshing", c.diff ? `difference: ${c.diff}` : ago];
  return [c.link ? "Up to date" : "Link down (local)", `${ago} · ${c.lines} lines · ${c.channels} ch · ${c.vod} VOD`];
}

function Load({ s, wide }) {
  const l = s.live || {};
  const [cv, cs] = l.copy ? copyLabel(l.copy) : [];
  const em = l.engine_mem;
  const up = !!s.live;
  return (
    <div className={cx("grid gap-2 grid-cols-2 sm:grid-cols-3", wide && (l.copy ? "xl:grid-cols-7" : "lg:grid-cols-6"))}>
      <Meter testid={`srv-${s.id}-clients`} icon={Users} label="Viewers" value={l.clients == null ? "—" : <ViewersCount n={l.clients} kind="server" id={s.id} title={s.name} testid={`srv-${s.id}-viewers-btn`} />} sub={s.max_clients ? `max ${s.max_clients}` : "no limit"}
        gauge={s.max_clients ? (up ? pct(l.clients || 0, s.max_clients) : null) : undefined} />
      <Meter testid={`srv-${s.id}-out`} icon={Activity} label="Output" value={l.out_mbps != null ? `${Number(l.out_mbps).toFixed(1)} Mb/s` : "—"} sub="to viewers" />
      <Meter testid={`srv-${s.id}-cpu`} icon={Cpu} label="CPU" value={l.cpu != null ? `${l.cpu}%` : "—"} sub={l.cores ? `${l.cores} cores` : ""} gauge={l.cpu != null ? Number(l.cpu) : null} />
      <Meter testid={`srv-${s.id}-ram`} icon={MemoryStick} label="RAM" value={l.mem_total ? `${pct(l.mem_used, l.mem_total)}%` : "—"} sub={l.mem_total ? `${fmt.bytes(l.mem_used)} / ${fmt.bytes(l.mem_total)}` : ""}
        gauge={l.mem_total ? pct(l.mem_used, l.mem_total) : null} />
      <Meter testid={`srv-${s.id}-engine-ram`} icon={Boxes} label="Engine RAM" value={em ? fmt.bytes(em.used) : "—"}
        sub={em?.limit ? `limit ${fmt.bytes(em.limit)}${em.auto ? " · auto" : " · fixed"}` : ""} gauge={em ? (em.limit ? pct(em.used, em.limit) : undefined) : null} />
      {l.copy && <Meter testid={`srv-${s.id}-copy`} icon={Copy} label="Local copy" value={cv} sub={cs} />}
      <Meter testid={`srv-${s.id}-gpu`} icon={Zap} label="GPU" value={!l.gpu ? "None" : l.gpu.enc ? { nvenc: "NVIDIA NVENC", vaapi: "Intel Quick Sync" }[l.gpu.enc] || l.gpu.enc : l.gpu.nvdec ? "NVDEC only" : "Not usable"}
        sub={!l.gpu ? "transcodes use the CPU" : l.gpu.error || (l.gpu.nvdec ? "NVDEC decoding on" : "")} />
    </div>
  );
}

// card frame: a thin bar on the left edge shows the server state
const ACCENT = { online: "bg-emerald-500 shadow-[0_0_10px_rgba(16,185,129,0.45)]", offline: "bg-rose-500/80", failed: "bg-rose-600", waiting: "bg-amber-500 animate-pulse", installing: "bg-blue-500 animate-pulse" };
const TILE = { main: "bg-blue-500/10 border-blue-500/25 text-blue-300", lb: "bg-slate-800/80 border-white/10 text-slate-300", proxy: "bg-sky-500/10 border-sky-500/25 text-sky-300" };
const ROLE = { main: ["Main", "bg-blue-500/10 text-blue-300 border-blue-500/20"], lb: ["Load balancer", "bg-white/[0.04] text-slate-400 border-white/10"], proxy: ["VPS proxy", "bg-sky-500/10 text-sky-300 border-sky-500/20"] };

function Shell({ st, testid, children }) {
  return (
    <div data-testid={testid} data-state={st} className="relative rounded-xl bg-surface border border-white/10 shadow-lg shadow-black/20 overflow-hidden transition-colors hover:border-white/[0.16]">
      <span className={cx("absolute inset-y-0 left-0 w-[3px]", ACCENT[st] || ACCENT.offline)} />
      {children}
    </div>
  );
}

function Head({ s, icon: Icon, name, lines, badges }) {
  const [rl, rc] = ROLE[s.role] || ROLE.lb;
  return (
    <div className="pl-5 pr-4 sm:pr-5 py-4 flex flex-wrap items-start justify-between gap-3 border-b border-white/[0.06] bg-gradient-to-b from-white/[0.02] to-transparent">
      <div className="flex items-start gap-3 min-w-[min(100%,15rem)] flex-1">
        <div className={cx("w-10 h-10 rounded-lg grid place-items-center shrink-0 border", TILE[s.role] || TILE.lb)}><Icon className="w-[18px] h-[18px]" /></div>
        <div className="min-w-0 space-y-0.5">
          <div className="flex items-center gap-2 min-w-0">{name}<span className={cx("shrink-0 text-[9px] uppercase tracking-wider px-1.5 py-0.5 rounded border", rc)}>{rl}</span>{!s.enabled && s.role !== "main" && <span className="shrink-0 text-[9px] uppercase tracking-wider px-1.5 py-0.5 rounded border border-amber-500/30 text-amber-300" data-testid={`srv-paused-${s.id}`}>no new viewers</span>}</div>
          {lines}
        </div>
      </div>
      <div className="flex flex-wrap items-center justify-end gap-1.5">{badges}</div>
    </div>
  );
}

// first domain of the list; a load balancer with none shows the name of its SSL certificate (sslip.io or its domain)
function DomainLine({ s, testid }) {
  const d = s.domains || [];
  const c = !d.length && s.role === "lb" ? certOf(s) : null;
  const name = d[0] || (c?.st === "active" ? c.dom : "");
  if (!name) return null;
  return (
    <div className="flex items-center gap-1.5 text-[11px] font-mono text-blue-300/90 min-w-0" data-testid={testid} title={d.length ? "" : "Name of its SSL certificate"}>
      {d.length ? <Globe className="w-3 h-3 shrink-0" /> : <ShieldCheck className="w-3 h-3 shrink-0 text-emerald-300" />}<span className="truncate">{name}</span>{d.length > 1 && <span className="shrink-0 text-slate-500">+{d.length - 1}</span>}
    </div>
  );
}

const SSL_CHIP = {
  on: ["HTTPS active", "border-emerald-500/30 bg-emerald-500/10 text-emerald-300"],
  ready: ["Certificate ready · SSL off", "border-white/10 bg-white/[0.04] text-slate-400"],
  busy: ["Working…", "border-blue-500/30 bg-blue-500/10 text-blue-300"],
  failed: ["Failed", "border-rose-500/30 bg-rose-500/10 text-rose-300"],
  off: ["HTTP only", "border-white/10 bg-white/[0.04] text-slate-400"],
};
const sslState = (st, enabled) => (st === "issuing" || st === "testing" ? "busy" : st.startsWith("failed") ? "failed" : st === "active" ? (enabled ? "on" : "ready") : "off");
const SslChip = ({ k, testid }) => <span data-testid={testid} className={cx("shrink-0 inline-flex items-center h-5 px-1.5 rounded border text-[10px] font-mono", SSL_CHIP[k][1])}>{SSL_CHIP[k][0]}</span>;

// footer of a load balancer / proxy card: last contact, routine actions, then Remove apart
function Foot({ s, p, onLog, onTools, onUpdate, onEdit, onDel }) {
  return (
    <div className="pl-5 pr-3 sm:pr-4 py-2 bg-black/25 border-t border-white/[0.06] flex items-center justify-between gap-3">
      <span className="flex items-center gap-1.5 text-[11px] font-mono text-slate-500 min-w-0" data-testid={`${p}-seen-${s.id}`}><Clock className="w-3 h-3 shrink-0" /><span className="truncate">{s.last_seen ? `last seen ${fmt.dateTime(s.last_seen)}` : "never connected"}</span></span>
      <div className="flex items-center gap-1 shrink-0">
        <div className="flex items-center gap-0.5 p-0.5 rounded-lg bg-white/[0.03] border border-white/[0.06]">
          <IconBtn icon={ScrollText} title="Installation log" onClick={onLog} data-testid={`${p}-log-${s.id}`} />
          <IconBtn icon={Wrench} title="Server tools" onClick={onTools} data-testid={`${p}-tools-${s.id}`} />
          <IconBtn icon={Download} title="Update binaries" onClick={onUpdate} data-testid={`${p}-update-${s.id}`} />
          <IconBtn icon={Pencil} title="Edit" onClick={onEdit} data-testid={`${p}-edit-${s.id}`} />
        </div>
        <div className="pl-1 ml-0.5 border-l border-white/10"><IconBtn icon={Trash2} tone="danger" title="Remove" onClick={onDel} data-testid={`${p}-delete-${s.id}`} /></div>
      </div>
    </div>
  );
}

const sslip = (ip) => (ip ? `${ip.replace(/\./g, "-")}.sslip.io` : "");

// Domain & SSL on/off for one server, like XC VM's "Enable HTTPS" (off by default; "Get certificate" turns it on)
function SslSwitch({ s, reload, testid }) {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  const flip = async (on) => {
    setBusy(true);
    try { await api(`/admin/servers/${s.id}`, { method: "PUT", body: { ssl_enabled: on } }); toast(on ? "SSL turned on" : "SSL turned off: HTTPS requests now go to HTTP"); reload(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <div className={cx("flex flex-wrap items-center gap-x-3 gap-y-1", busy && "opacity-60 pointer-events-none")}>
      <Toggle testid={testid} checked={!!s.ssl_enabled} onChange={flip} label="Enable SSL (HTTPS)" />
      <span className="text-[11px] text-slate-500" data-testid={`${testid}-help`}>{s.ssl_enabled ? "Viewers and apps get the HTTPS address once the certificate is active." : "Off: links use HTTP and HTTPS requests are sent to the HTTP address."}</span>
    </div>
  );
}

// out of rotation (np_lbwatch): link to the panel lost or viewer port not answering the main
function HealthBadge({ s }) {
  if (!s.live || !s.health || s.health === "ok" || !s.enabled) return null;
  return (
    <span data-testid={`srv-health-${s.id}`} className="inline-flex items-center gap-1 px-2 h-6 rounded-md border border-rose-500/30 bg-rose-500/10 text-rose-300 text-[11px] font-mono" title="New viewers are sent to the other servers">
      <Unplug className="w-3 h-3" />{s.health === "unreachable" ? "port not answering" : "link lost"}
    </span>
  );
}

// main <-> load balancer traffic: encrypted once the load balancer was updated (np_link)
function LinkBadge({ s }) {
  const on = !!s.link_fp;
  return (
    <span data-testid={`srv-link-${s.id}`} title={on ? "Panel traffic with this load balancer is encrypted (TLS 1.3, pinned certificates)" : "Click Update on this load balancer to encrypt its traffic with the main server"}
      className={`inline-flex items-center gap-1 px-2 h-6 rounded-md border text-[11px] font-mono ${on ? "border-emerald-500/30 bg-emerald-500/10 text-emerald-300" : "border-amber-500/30 bg-amber-500/10 text-amber-300"}`}>
      {on ? <Lock className="w-3 h-3" /> : <LockOpen className="w-3 h-3" />}{on ? "encrypted link" : "not encrypted · update"}
    </span>
  );
}

// a server's certificate state: main from the database (its own, else the first domain with a certificate of its own),
// load balancer from its engine
function certOf(s) {
  if (s.role === "main") {
    const own = { st: s.ssl_status || "", dom: s.domain, exp: s.ssl_expires };
    const first = (s.domain_certs || []).find((c) => c.status === "active");
    return own.st !== "active" && first ? { st: "active", dom: hostOf(first.address), exp: first.expires } : own;
  }
  const live = s.live?.ssl;
  return { st: live?.status || (s.ssl_status === "issuing" || s.ssl_status === "testing" ? "" : s.ssl_status) || "", dom: live?.domain || s.domain, exp: live?.expires };
}

// main card: the other domains with a certificate of their own (Edit server > Domains & IPs)
function DomainCerts({ s, shown }) {
  const xs = (s.domain_certs || []).filter((c) => hostOf(c.address) !== shown);
  if (!xs.length) return null;
  const tone = xs.some((c) => c.status.startsWith("failed")) ? "text-rose-300" : xs.some((c) => c.status === "issuing") ? "text-blue-300" : "text-slate-400";
  const list = xs.map((c) => `${hostOf(c.address)}: ${c.status === "active" ? `expires ${fmt.dateTime(c.expires)}` : c.status}`).join("\n");
  return <span className={cx("text-[11px] font-mono shrink-0", tone)} title={list} data-testid="main-cert-domains">+{xs.length} domain certificate{xs.length > 1 ? "s" : ""}</span>;
}

// on the card: the certificate only (state, address, expiry, renewal); it is managed in Edit server > SSL certificate
function CertRow({ s, onManage }) {
  const main = s.role === "main";
  const t = (x) => (main ? `main-cert${x}` : `lb-cert${x}-${s.id}`);
  const { st, dom, exp } = certOf(s);
  const k = sslState(st, s.ssl_enabled);
  const url = k === "on" && dom ? `https://${dom}:${s.https_port}` : "";
  const rn = st === "active" ? renewInfo(exp) : null;
  return (
    <div className="border-t border-white/[0.06] bg-slate-950/20 pl-5 pr-4 sm:pr-5 py-2.5 flex flex-wrap items-center gap-x-3 gap-y-1.5" data-testid={t("")}>
      <ShieldCheck className={cx("w-4 h-4 shrink-0", k === "on" ? "text-emerald-300" : k === "failed" ? "text-rose-300" : "text-slate-500")} />
      <span className="text-xs font-semibold text-slate-200 shrink-0">SSL certificate</span>
      <SslChip k={k} testid={t("-chip")} />
      {url ? <a href={url} target="_blank" rel="noreferrer" className="font-mono text-[11px] text-blue-300 hover:underline truncate min-w-0" data-testid={t("-link")}>{url}</a>
        : dom && st === "active" ? <span className="font-mono text-[11px] text-slate-400 truncate min-w-0" data-testid={t("-domain")}>{dom}</span> : null}
      {exp && st === "active" && <span className="font-mono text-[11px] text-slate-400 shrink-0" data-testid={t("-expires")}>expires {fmt.dateTime(exp)}</span>}
      {rn && <span className={cx("text-[11px]", rn[1])} data-testid={t("-renew")}>{rn[0]}</span>}
      {k === "failed" && <span className="text-[11px] font-mono text-rose-300 truncate min-w-0" title={st} data-testid={t("-error")}>{st}</span>}
      {main && <DomainCerts s={s} shown={dom} />}
      <Button className="ml-auto h-7 px-2.5" icon={Settings2} onClick={onManage} data-testid={t("-manage-btn")}>Manage</Button>
    </div>
  );
}

function ModeSwitch({ mode, setMode, ids }) {
  return (
    <div className="inline-flex p-0.5 rounded-lg bg-black/40 border border-white/10">
      {[["sslip", "Free address (sslip.io)"], ["domain", "My domain"]].map(([m, l]) => (
        <button key={m} type="button" onClick={() => setMode(m)} data-testid={ids[m]}
          className={cx("px-2.5 h-7 rounded-md text-[11px] font-medium transition-colors", mode === m ? "bg-blue-600/25 text-blue-100" : "text-slate-400 hover:text-slate-200")}>{l}</button>
      ))}
    </div>
  );
}

const hostDomains = (s) => (s.domains || []).filter((d) => !d.includes("://") && !d.includes(":"));
const RENEW_NOTE = "Renews automatically 30 days before it expires.";

// Edit server > SSL certificate (load balancer): its engine gets the certificate and renews it
function LbSsl({ s, reload }) {
  const toast = useToast();
  const live = s.live?.ssl;
  const [mode, setMode] = useState(s.domain && s.domain !== sslip(s.ip) ? "domain" : "sslip");
  const [domain, setDomain] = useState(s.domain && s.domain !== sslip(s.ip) ? s.domain : hostDomains(s)[0] || "");
  const [busy, setBusy] = useState("");
  const { st, exp } = certOf(s);
  const working = st === "issuing" || st === "testing" || !!busy;
  const run = async (test) => {
    setBusy(test ? "test" : "issue");
    try { await api(`/admin/servers/${s.id}/ssl`, { method: "POST", body: { mode, domain, test } }); toast(test ? "Checking the address…" : "Requesting the certificate…"); reload(); } catch (e) { toast(e.message, "err"); }
    setBusy("");
  };
  const name = mode === "sslip" ? sslip(s.ip) : domain;
  const tone = st === "active" ? "text-emerald-300" : st.startsWith("failed") ? "text-rose-300" : "text-slate-400";
  const rn = st === "active" ? renewInfo(exp) : null;
  return (
    <div className="space-y-3" data-testid={`lb-ssl-${s.id}`}>
      <SslSwitch s={s} reload={reload} testid={`lb-ssl-enabled-toggle-${s.id}`} />
      <ModeSwitch mode={mode} setMode={setMode} ids={{ sslip: `lb-ssl-mode-sslip-${s.id}`, domain: `lb-ssl-mode-domain-${s.id}` }} />
      {mode === "sslip"
        ? <p className="text-[11px] text-slate-500">Works right away, no DNS needed: <span className="font-mono text-slate-300" data-testid={`lb-ssl-sslip-${s.id}`}>{sslip(s.ip)}</span></p>
        : <><Input data-testid={`lb-ssl-domain-input-${s.id}`} list={`lb-ssl-domains-${s.id}`} placeholder={`lb1.example.com → A record to ${s.ip}`} value={domain} onChange={(e) => setDomain(e.target.value.trim())} />
          <datalist id={`lb-ssl-domains-${s.id}`}>{hostDomains(s).map((d) => <option key={d} value={d} />)}</datalist></>}
      <div className="flex flex-wrap items-center gap-2">
        <Button data-testid={`lb-ssl-test-btn-${s.id}`} loading={busy === "test"} disabled={!name || working || !online(s)} onClick={() => run(true)} icon={Globe}>Verify</Button>
        <Button data-testid={`lb-ssl-issue-btn-${s.id}`} variant="primary" loading={busy === "issue"} disabled={!name || working || !online(s)} onClick={() => run(false)} icon={Lock}>Get certificate</Button>
        <span data-testid={`lb-ssl-status-${s.id}`} className={cx("text-[11px] font-mono", tone)}>
          {st === "issuing" ? "Requesting the certificate…" : st === "testing" ? "Checking the address…" : st || (online(s) ? "No certificate yet" : "Server offline")}
        </span>
      </div>
      {st === "active" && live?.domain && (
        <div className="flex flex-wrap gap-x-4 gap-y-1 text-[11px] font-mono">
          {s.ssl_enabled && <a className="text-blue-300 hover:underline" href={`https://${live.domain}:${s.https_port}`} target="_blank" rel="noreferrer" data-testid={`lb-ssl-link-${s.id}`}>https://{live.domain}:{s.https_port}</a>}
          {live.expires && <span className="text-slate-400" data-testid={`lb-ssl-expires-${s.id}`}>expires {fmt.dateTime(live.expires)}</span>}
          {rn && <span className={cx("font-sans", rn[1])} data-testid={`lb-ssl-renew-${s.id}`}>{rn[0]}</span>}
        </div>
      )}
      <p className="text-[10px] text-slate-500">{RENEW_NOTE} Port 80 of this server must reach it for the free certificate. {s.ssl_enabled ? `HTTPS viewers are sent to port ${s.https_port}; HTTP viewers keep using port ${s.http_port}.` : `Every viewer uses HTTP on port ${s.http_port}.`}</p>
    </div>
  );
}

// Edit server > SSL certificate (main server): Let's Encrypt through np-cert.sh, renewed by the panel and a daily timer
function SslCard({ main, reload }) {
  const toast = useToast();
  const free = sslip(main.ip);
  const [mode, setMode] = useState(main.domain && main.domain !== free ? "domain" : "sslip");
  const [domain, setDomain] = useState(main.domain && main.domain !== free ? main.domain : hostDomains(main)[0] || "");
  const [usePl, setUsePl] = useState(true);
  const [busy, setBusy] = useState("");
  const name = mode === "sslip" ? free : domain;
  const run = async (test) => {
    setBusy(test ? "test" : "issue");
    try { await api("/admin/servers/1/ssl", { method: "POST", body: { domain: name, test, use_in_playlists: usePl } }); toast(test ? "Checking the domain…" : "Requesting the certificate…"); reload(); } catch (e) { toast(e.message, "err"); }
    setBusy("");
  };
  const st = main.ssl_status || "";
  const working = st === "issuing" || st === "testing" || !!busy;
  const tone = st === "active" ? "text-emerald-300" : st.startsWith("failed") ? "text-rose-300" : "text-slate-400";
  const rn = st === "active" ? renewInfo(main.ssl_expires) : null;
  return (
    <div className="space-y-3" data-testid="ssl-card">
      <SslSwitch s={main} reload={reload} testid="ssl-enabled-toggle" />
      <p className="text-[11px] text-slate-500">Get a free Let's Encrypt certificate for the free address, or for your domain: point an A record to <span className="font-mono text-slate-300">{main.ip || "this server"}</span> (a Cloudflare proxied record works too: the real viewer IPs are then read from Cloudflare). Domains behind a reverse proxy, more than one domain, and a certificate for each of your other domains: tab Domains &amp; IPs.</p>
      <ModeSwitch mode={mode} setMode={setMode} ids={{ sslip: "ssl-use-sslip-btn", domain: "ssl-mode-domain-btn" }} />
      {mode === "sslip"
        ? <p className="text-[11px] text-slate-500">Works right away, no DNS needed: <span className="font-mono text-slate-300" data-testid="ssl-sslip">{free || "set the IP of this server first"}</span></p>
        : <><Input data-testid="ssl-domain-input" list="ssl-main-domains" placeholder="tv.example.com" value={domain} onChange={(e) => setDomain(e.target.value.trim())} />
          <datalist id="ssl-main-domains">{hostDomains(main).map((d) => <option key={d} value={d} />)}</datalist></>}
      <div className="flex flex-wrap items-center gap-2">
        <Button data-testid="ssl-test-btn" loading={busy === "test"} disabled={!name || working} onClick={() => run(true)} icon={Globe}>Verify</Button>
        <Button data-testid="ssl-issue-btn" variant="primary" loading={busy === "issue"} disabled={!name || working} onClick={() => run(false)} icon={Lock}>Get certificate</Button>
        <span data-testid="ssl-status" className={cx("text-[11px] font-mono", tone)}>{st === "testing" ? "Checking the domain…" : st === "issuing" ? "Requesting the certificate…" : st || "No certificate yet"}</span>
      </div>
      <Toggle testid="ssl-use-playlists-toggle" checked={usePl} onChange={setUsePl} label="Use this address in playlists and apps (first in Domains & IPs)" />
      {st === "active" && (
        <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-[11px] font-mono">
          {main.domain && main.ssl_enabled && <a className="text-blue-300 hover:underline" href={`https://${main.domain}:${main.https_port}`} target="_blank" rel="noreferrer" data-testid="ssl-https-link">https://{main.domain}:{main.https_port}</a>}
          {main.ssl_expires && <span className="text-slate-400" data-testid="ssl-expires">expires {fmt.dateTime(main.ssl_expires)}</span>}
          {rn && <span className={cx("font-sans", rn[1])} data-testid="ssl-renew">{rn[0]}</span>}
        </div>
      )}
      <p className="text-[10px] text-slate-500">{RENEW_NOTE} Port 80 of this server must reach it.</p>
    </div>
  );
}

const PROTECTS_HINT = "Servers whose viewers all go through this proxy (Enable proxy). Leave empty for a proxy used only by anti-block regions: it reaches every server.";

// servers a proxy can protect (main + load balancers)
function ParentPicker({ rows, value, onChange, testid }) {
  const opts = rows.filter((r) => r.role !== "proxy");
  const flip = (id) => onChange(value.includes(id) ? value.filter((x) => x !== id) : [...value, id]);
  return (
    <div className="flex flex-wrap gap-1.5" data-testid={testid}>
      {opts.map((r) => (
        <button type="button" key={r.id} onClick={() => flip(r.id)} data-testid={`${testid}-${r.id}`}
          className={cx("px-3 h-8 rounded-md border text-xs font-medium transition-colors", value.includes(r.id) ? "border-blue-500/60 bg-blue-600/20 text-blue-100" : "border-white/10 text-slate-400 hover:text-slate-200")}>
          {r.name}<span className="ml-1.5 text-[10px] uppercase text-slate-500">{r.role === "main" ? "main" : "LB"}</span>
        </button>
      ))}
    </div>
  );
}

const proxiesOf = (rows, id) => rows.filter((r) => r.role === "proxy" && (r.parent_ids || []).includes(id));

// on a main / LB card: whether its viewers go through proxies
function ProxyBadge({ s, rows }) {
  if (!s.enable_proxy) return null;
  const ps = proxiesOf(rows, s.id).filter((p) => p.enabled);
  const up = ps.filter(online).length;
  return (
    <span data-testid={`srv-proxy-badge-${s.id}`} className={cx("inline-flex items-center gap-1 px-2 h-6 rounded-md border text-[11px] font-mono", up ? "border-emerald-500/30 bg-emerald-500/10 text-emerald-300" : "border-rose-500/30 bg-rose-500/10 text-rose-300")}>
      <Shield className="w-3 h-3" />{up ? `behind ${up}/${ps.length} prox${ps.length > 1 ? "ies" : "y"}` : "no proxy online: playback refused"}
    </span>
  );
}

const httpPort = (s) => s.live?.ports?.http || s.http_port;

function PortWarn({ s }) {
  const e = s.live?.ports?.error;
  if (e) return <p className="text-[11px] text-rose-300" data-testid={`srv-port-error-${s.id}`}>{e}. Viewers still use port {httpPort(s)}.</p>;
  const p = s.live?.ports?.http;
  return p && p !== s.http_port ? <p className="text-[11px] text-amber-300" data-testid={`srv-port-switching-${s.id}`}>Switching to port {s.http_port}…</p> : null;
}

const PORT_HELP = {
  main: "The load balancers and proxies are told the new address at once and switch to it as soon as it answers. The panel moves too.",
  lb: "The main server is told at once: it sends new viewers to the new port as soon as this server has opened it, and its proxies follow.",
  proxy: "The main server is told at once: new viewers of the servers it protects are sent to the new port as soon as it is open.",
};

// HTTP / HTTPS ports of a server, like XC_VM (a proxy has no HTTPS)
function PortFields({ f, setF, proxy, prefix, hint }) {
  const n = (k) => (e) => setF({ ...f, [k]: e.target.value === "" ? "" : Number(e.target.value) });
  return <>
    <Field label="HTTP port" hint={hint || "Port viewers and apps connect to"}><Input data-testid={`${prefix}-http-port-input`} type="number" value={f.http_port ?? ""} onChange={n("http_port")} /></Field>
    {!proxy && <Field label="HTTPS port" hint="Used once an SSL certificate is installed"><Input data-testid={`${prefix}-https-port-input`} type="number" value={f.https_port ?? ""} onChange={n("https_port")} /></Field>}
  </>;
}

const toPorts = (txt) => String(txt || "").split(/[\s,;]+/).filter(Boolean).map(Number);

// Extra HTTP / HTTPS ports and, on the main server, the ports of the admin & reseller panel (GitHub #15)
function ExtraPortFields({ f, setF, server, live }) {
  const main = server.role === "main";
  const open = (k, p) => (live?.ports?.[k] || []).includes(p);
  const state = (k, txt) => toPorts(txt).filter((p) => p > 0 && (server[`${k}_ports`] || []).includes(p)).map((p) => (
    <span key={p} data-testid={`edit-srv-${k}-state-${p}`} className={cx("px-1.5 py-0.5 rounded text-[10px] font-mono", open(k, p) ? "bg-emerald-500/15 text-emerald-300" : "bg-amber-500/15 text-amber-300")}>
      {p} {open(k, p) ? "open" : k === "extra_https" && !live?.ports?.https ? "waits for SSL" : "not open"}</span>));
  const all = [[f.http_port, "HTTP"], [f.https_port, "HTTPS"], ...toPorts(f.extra_http).map((p) => [p, "HTTP"]), ...toPorts(f.extra_https).map((p) => [p, "HTTPS"])]
    .filter(([p]) => Number.isInteger(p) && p > 0);
  const pp = f.panel_ports || [];
  return (
    <div className="sm:col-span-2 grid sm:grid-cols-2 gap-3" data-testid="edit-srv-extra-ports">
      <Field label="Extra HTTP ports" hint="More ports viewers and apps can use, separated by commas (e.g. 8080, 8000). Playlists keep giving the main port">
        <Input data-testid="edit-srv-extra-http-input" value={f.extra_http || ""} placeholder="8080, 8000" onChange={(e) => setF({ ...f, extra_http: e.target.value })} />
        <div className="flex flex-wrap gap-1 mt-1">{state("extra_http", f.extra_http)}</div>
      </Field>
      <Field label="Extra HTTPS ports" hint="Same, over HTTPS once an SSL certificate is installed (e.g. 8443)">
        <Input data-testid="edit-srv-extra-https-input" value={f.extra_https || ""} placeholder="8443" onChange={(e) => setF({ ...f, extra_https: e.target.value })} />
        <div className="flex flex-wrap gap-1 mt-1">{state("extra_https", f.extra_https)}</div>
      </Field>
      {main && <div className="sm:col-span-2 space-y-1.5" data-testid="edit-srv-panel-ports">
        <div className="text-xs font-semibold text-slate-200">Admin & reseller panel</div>
        <Select data-testid="edit-srv-panel-mode-select" value={f.panel_mode || "all"} onChange={(e) => setF({ ...f, panel_mode: e.target.value })}
          options={[{ value: "all", label: "On every port" }, { value: "ports", label: "Only on the ports picked below" }]} />
        {f.panel_mode === "ports" && <>
          <div className="flex flex-wrap gap-1.5">{all.map(([p, k]) => { const on = pp.includes(p); return (
            <button type="button" key={`${k}${p}`} data-testid={`edit-srv-panel-port-${p}`} onClick={() => setF({ ...f, panel_ports: on ? pp.filter((x) => x !== p) : [...pp, p] })}
              className={cx("px-2 py-0.5 rounded text-[11px] font-mono border transition-colors", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400 hover:text-slate-200")}>{p} · {k}</button>); })}</div>
          <p className="text-[11px] text-slate-500">The panel pages and the admin & reseller API answer only on these ports; the other ports serve the viewers only (streams, apps, playlists, MAG). While none of these ports is open, every port shows the panel, so you are never locked out.</p>
          {!pp.length && <p className="text-[11px] text-amber-300" data-testid="edit-srv-panel-ports-none">Pick at least one port, or choose “On every port”.</p>}
        </>}
      </div>}
    </div>
  );
}

// the panel follows the main server to its new port once that port answers
async function followMain(port, toast) {
  const url = `${window.location.protocol}//${window.location.hostname}:${port}`;
  for (let i = 0; i < 10; i++) {
    await new Promise((r) => setTimeout(r, 1500));
    try { await fetch(`${url}/api/info`, { mode: "no-cors", cache: "no-store" }); window.location.href = url + window.location.pathname; return; } catch { /* not open yet */ }
  }
  toast(`Port ${port} does not answer yet: check the error on the main server card`, "err");
}

const METHODS = [["password", "Root password", KeyRound], ["command", "One-line command", Terminal]];

// the command to paste on the new server, then its install log live (the main server installs it over SSH)
function JoinCommand({ join }) {
  const [s, setS] = useState(null);
  const box = useRef(null);
  usePoll(() => { api(`/admin/servers/${join.id}`).then(setS).catch(() => {}); }, 2000, [join.id]);
  useEffect(() => { if (box.current) box.current.scrollTop = box.current.scrollHeight; }, [s?.install_log]);
  const mins = Math.max(0, Math.round((join.join_expires * 1000 - Date.now()) / 60000));
  return (
    <div className="space-y-3" data-testid="join-command-view">
      <p className="text-[11px] text-slate-400">Paste this in a terminal on the new server (as root, or a user with sudo). It adds the panel's SSH key there, then the main server installs everything: the progress shows in that terminal and below. No password needed.</p>
      <div className="flex items-start gap-2">
        <pre data-testid="join-command-text" className="flex-1 min-w-0 max-h-40 overflow-auto rounded-md bg-black/40 border border-white/10 p-3 text-[11px] font-mono text-emerald-200 whitespace-pre-wrap break-all select-all">{join.join_command}</pre>
        <CopyBtn text={join.join_command} what="Install command copied" testid="join-command-copy-btn" />
      </div>
      <p className="text-[11px] text-amber-300" data-testid="join-command-expiry">Works for {mins} more minutes, until the server is online. The new server must reach the main server on its HTTP port, and the main server must reach the new server's SSH port.</p>
      <div className="flex items-center gap-2"><Status value={s?.status || "waiting"} testid="join-status" /><span className="text-[11px] font-mono text-slate-500">{s?.ip}</span></div>
      <pre ref={box} data-testid="join-install-log" className="h-48 overflow-y-auto rounded-md bg-black/40 border border-white/10 p-3 text-[11px] font-mono text-slate-300 whitespace-pre-wrap">{s?.install_log || "Waiting for the command to run on the server…"}</pre>
    </div>
  );
}

function AddServer({ open, onClose, onCreated, server, kind = "lb", rows = [], relay = false }) {
  const toast = useToast();
  const blank = { name: "", ip: "", ssh_port: 22, ssh_user: "root", ssh_password: "", http_port: 80, https_port: 443, max_clients: 0, notes: "", role: kind, parent_ids: [] };
  const proxy = (server?.role || kind) === "proxy";
  const [f, setF] = useState(blank);
  const [busy, setBusy] = useState(false);
  const [method, setMethod] = useState("password");
  const [join, setJoin] = useState(null);
  useEffect(() => { if (open) { setF(server ? { ...blank, ...server, ssh_password: "" } : blank); setMethod("password"); setJoin(null); } }, [open, kind]); // eslint-disable-line react-hooks/exhaustive-deps
  const s = (k) => (e) => setF({ ...f, [k]: e.target.type === "number" ? Number(e.target.value) : e.target.value });
  const cmd = method === "command";
  const save = async () => {
    setBusy(true);
    try {
      if (cmd) {
        setJoin(server
          ? await api(`/admin/servers/${server.id}/join`, { method: "POST", body: { ssh_port: f.ssh_port } })
          : await api("/admin/servers", { method: "POST", body: { ...f, ssh_password: "", install_method: "command" } }));
      } else {
        const r = server
          ? (await api(`/admin/servers/${server.id}/install`, { method: "POST", body: { ssh_user: f.ssh_user, ssh_password: f.ssh_password, ssh_port: f.ssh_port } }), server)
          : await api("/admin/servers", { method: "POST", body: f });
        setF(blank);
        onCreated(r);
      }
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const footer = join
    ? <Button variant="primary" onClick={onClose} data-testid="join-done-btn">Done</Button>
    : <><Button onClick={onClose} data-testid="add-server-cancel-btn">Cancel</Button><Button variant="primary" icon={cmd ? Terminal : Download} loading={busy} onClick={save} data-testid="add-server-install-btn">{cmd ? "Create command" : "Install"}</Button></>;
  return (
    <Modal open={open} onClose={onClose} wide={!!join} title={server ? `Reinstall ${server.name}` : relay ? "Add VPS relay (anti-block)" : proxy ? "Add proxy" : "Add load balancer"} testid="add-server-modal" footer={footer}>
      {join ? <JoinCommand join={join} /> : <div className="space-y-3">
        {relay && !server && <p className="text-[11px] text-slate-300 rounded-md bg-blue-500/10 border border-blue-500/20 p-2.5" data-testid="add-relay-vps-help">This VPS serves the stream to the viewers of your anti-block regions: they connect to it and stay on it, and it fetches what they watch (live, movies, series, catch-up) from the right server. Nothing to choose; add it to a region afterwards.</p>}
        {proxy && !relay && !server && <p className="text-[11px] text-slate-300 rounded-md bg-blue-500/10 border border-blue-500/20 p-2.5" data-testid="add-proxy-help">A proxy is a small server placed in front of your main server or load balancers. When "Enable proxy" is on for a server, its viewers are sent to one of its proxies, which forwards the stream: the server's own address is never given to them.</p>}
        <Tabs tabs={METHODS} value={method} onChange={setMethod} testid="install-method" />
        {cmd
          ? <p className="text-[11px] text-slate-400" data-testid="install-method-command-help">No password: the panel gives you one command to paste on the new server. Use it when root password login is off (most cloud VMs) or you only have a sudo user. The main server then installs the Go streaming engine over SSH with its own key.</p>
          : <p className="text-[11px] text-slate-400">The panel connects once over SSH as root, installs the Go streaming engine as a service, tunes the network and adds its own SSH key for future updates. <span className="text-slate-200">The password is used for this installation only and is never saved.</span></p>}
        <div className="grid sm:grid-cols-2 gap-3">
          {!server && <>
            <Field label="Name"><Input data-testid="srv-name-input" value={f.name} onChange={s("name")} placeholder={proxy ? "Proxy Paris 1" : "LB Montreal 1"} /></Field>
            <Field label="IP address *"><Input data-testid="srv-ip-input" value={f.ip} onChange={s("ip")} placeholder="203.0.113.10" /></Field>
            <PortFields f={f} setF={setF} proxy={proxy} prefix="srv" hint="80 by default. If XC_VM already runs on this server it uses 80: pick another port (e.g. 25461)" />
            {!proxy && <Field label="Max viewers" hint="0 = no limit"><Input data-testid="srv-max-clients-input" type="number" value={f.max_clients} onChange={s("max_clients")} /></Field>}
            {proxy && !relay && <Field label="Protects" className="sm:col-span-2" hint={PROTECTS_HINT}><ParentPicker rows={rows} value={f.parent_ids} onChange={(v) => setF({ ...f, parent_ids: v })} testid="srv-parents" /></Field>}
          </>}
          <Field label="SSH port"><Input data-testid="srv-ssh-port-input" type="number" value={f.ssh_port} onChange={s("ssh_port")} /></Field>
          {!cmd && <>
            <Field label="SSH user"><Input data-testid="srv-ssh-user-input" value={f.ssh_user} onChange={s("ssh_user")} /></Field>
            <Field label="Root password *" className="sm:col-span-2"><Input data-testid="srv-ssh-password-input" type="password" autoComplete="new-password" value={f.ssh_password} onChange={s("ssh_password")} /></Field>
          </>}
          {!server && <Field label="Notes" className="sm:col-span-2"><Textarea data-testid="srv-notes-input" value={f.notes} onChange={s("notes")} /></Field>}
        </div>
      </div>}
    </Modal>
  );
}

const GEO_MODES = [{ value: "high_priority", label: "High priority" }, { value: "low_priority", label: "Low priority" }, { value: "strict", label: "Strict" }];

// Edit server > Load balancing, like XC VM: network speed (Settings > Load balancing "guaranteed speed"), timeshift only, GeoIP
function LbFields({ f, setF }) {
  return (
    <div className="sm:col-span-2 grid sm:grid-cols-2 gap-3 border-t border-white/5 pt-3" data-testid="edit-srv-lb-section">
      <div className="sm:col-span-2 text-xs font-semibold text-slate-200">Load balancing</div>
      <Field label="Network speed (Mb/s)" hint="Guaranteed speed of this server, used by Settings > Load balancing. 0 = not set (1000)">
        <Input data-testid="edit-srv-net-speed-input" type="number" min="0" value={f.net_speed_mbps ?? 0} onChange={(e) => setF({ ...f, net_speed_mbps: e.target.value === "" ? 0 : Number(e.target.value) })} />
      </Field>
      <Field label="Private IP" hint="Internal network address. Servers that both have one pull channels from each other through it">
        <Input data-testid="edit-srv-private-ip-input" value={f.private_ip || ""} placeholder="10.0.0.2" onChange={(e) => setF({ ...f, private_ip: e.target.value.trim() })} />
      </Field>
      <div className="flex items-end pb-2"><Toggle testid="edit-srv-timeshift-only-toggle" checked={!!f.timeshift_only} onChange={(x) => setF({ ...f, timeshift_only: x })} label="Timeshift only (no live viewers, archives only)" /></div>
      <div className="sm:col-span-2"><Toggle testid="edit-srv-geoip-toggle" checked={!!f.geoip_enabled} onChange={(x) => setF({ ...f, geoip_enabled: x })} label="GeoIP load balancing" /></div>
      {f.geoip_enabled && <>
        <Field label="GeoIP countries" hint="Country codes separated by commas (e.g. CA, US). Viewers from these countries go to this server first.">
          <Input data-testid="edit-srv-geoip-countries-input" value={f.geoip_cc || ""} placeholder="CA, US" onChange={(e) => setF({ ...f, geoip_cc: e.target.value })} />
        </Field>
        <Field label="GeoIP priority" hint="For viewers from other countries: high = like any server, low = only after the others, strict = never">
          <Select data-testid="edit-srv-geoip-mode-select" options={GEO_MODES} value={f.geoip_mode || "high_priority"} onChange={(e) => setF({ ...f, geoip_mode: e.target.value })} />
        </Field>
      </>}
    </div>
  );
}

const asItems = (rows) => rows.map((r) => ({ address: r.address, playlist: r.playlist !== false }));

function EditServer({ server, startTab, onClose, onSaved, reload, rows = [] }) {
  const toast = useToast();
  const [f, setF] = useState({});
  useEffect(() => {
    if (!server) return;
    const lb = server.role === "proxy" ? { parent_ids: server.parent_ids || [], exit_proxy_id: server.exit_proxy_id || 0 }
      : { net_speed_mbps: server.net_speed_mbps ?? 0, private_ip: server.private_ip || "", timeshift_only: !!server.timeshift_only, geoip_enabled: !!server.geoip_enabled, geoip_mode: server.geoip_mode || "high_priority", geoip_cc: (server.geoip_countries || []).join(", ") };
    const px = server.role === "proxy" ? {} : { extra_http: (server.extra_http_ports || []).join(", "), extra_https: (server.extra_https_ports || []).join(", "),
      panel_mode: (server.panel_ports || []).length ? "ports" : "all", panel_ports: server.panel_ports || [] };
    setF({ name: server.name, max_clients: server.max_clients, enabled: server.enabled, notes: server.notes, ip: server.ip, enable_proxy: !!server.enable_proxy, http_port: server.http_port, https_port: server.https_port, ...lb, ...px });
  }, [server]);
  const mine = server ? proxiesOf(rows, server.id) : [];
  const hasDomains = !!server && server.role !== "proxy";
  // the SSL tab follows the live state (certificate requests run while the window is open)
  const cur = (server && rows.find((r) => r.id === server.id)) || server;
  const [tab, setTab] = useState("details");
  const [doms, setDoms] = useState(null);
  const [list, setList] = useState([]);
  const [checking, setChecking] = useState(null);
  const [certBusy, setCertBusy] = useState(null);
  useEffect(() => {
    setTab(startTab || "details"); setDoms(null); setList([]);
    if (server && server.role !== "proxy") api(`/admin/servers/${server.id}/domains`).then((d) => { setDoms(d); setList(asItems(d.rows)); }).catch((e) => toast(e.message, "err"));
  }, [server]); // eslint-disable-line react-hooks/exhaustive-deps
  // a certificate being requested: follow it (the list being edited is kept)
  useEffect(() => {
    if (!server || !doms?.rows?.some((r) => r.ssl_status === "issuing")) return;
    const t = setTimeout(() => api(`/admin/servers/${server.id}/domains`).then((d) => { setDoms(d); if (!d.rows.some((r) => r.ssl_status === "issuing")) reload(); }).catch(() => {}), 3000);
    return () => clearTimeout(t);
  }, [doms]); // eslint-disable-line react-hooks/exhaustive-deps
  const recheck = async (id) => {
    setChecking(id);
    try { setDoms(await api(`/admin/servers/${server.id}/domains/${id}/check`, { method: "POST" })); } catch (e) { toast(e.message, "err"); }
    setChecking(null);
  };
  const getCert = async (id) => {
    setCertBusy(id);
    try { setDoms(await api(`/admin/servers/${server.id}/domains/${id}/ssl`, { method: "POST" })); toast("Requesting the certificate…"); reload(); } catch (e) { toast(e.message, "err"); }
    setCertBusy(null);
  };
  const lbCert = cur?.role === "lb" ? certOf(cur) : null;
  const [exits, setExits] = useState([]);
  useEffect(() => { if (server?.role === "proxy") api("/admin/proxies", { query: { per_page: 500 } }).then((d) => setExits(d.rows)).catch(() => setExits([])); }, [server]);
  const save = async () => {
    try {
      const { geoip_cc, extra_http, extra_https, panel_mode, panel_ports, ...body } = f;
      if (server.role !== "proxy") { body.extra_http_ports = toPorts(extra_http); body.extra_https_ports = toPorts(extra_https); }
      if (server.role === "main") {
        if (panel_mode === "ports" && !panel_ports.length) { toast("Admin & reseller panel: pick at least one port", "err"); return; }
        body.panel_ports = panel_mode === "ports" ? panel_ports : [];
      }
      if (geoip_cc !== undefined && f.geoip_enabled) body.geoip_countries = geoip_cc.split(/[\s,;]+/).map((x) => x.trim().toUpperCase()).filter(Boolean);
      const items = list.map((d, i) => ({ ...d, playlist: i === 0 || d.playlist }));
      if (doms && JSON.stringify(items) !== JSON.stringify(asItems(doms.rows))) await api(`/admin/servers/${server.id}/domains`, { method: "PUT", body: { domains: items } });
      await api(`/admin/servers/${server.id}`, { method: "PUT", body });
      toast("Saved");
      onSaved();
      const tls = window.location.protocol === "https:";
      const [next, prev] = tls ? [f.https_port, server.https_port] : [f.http_port, server.http_port];
      const here = Number(window.location.port || (tls ? 443 : 80));
      if (server.role === "main" && next !== prev && here === prev) { toast(`The panel moves to port ${next}`); followMain(next, toast); return; }
      // this port no longer shows the panel: go to a panel port of the same kind (HTTP / HTTPS)
      const pp = body.panel_ports || [];
      if (server.role === "main" && pp.length && !pp.includes(here)) {
        const same = pp.filter((p) => (tls ? [f.https_port, ...body.extra_https_ports] : [f.http_port, ...body.extra_http_ports]).includes(p));
        if (same.length) { toast(`The panel moves to port ${same[0]}`); followMain(same[0], toast); } else toast(`This port no longer shows the panel: open it on port ${pp[0]}`);
      }
    } catch (e) { toast(e.message, "err"); }
  };
  return (
    <Modal open={!!server} onClose={onClose} title={`Edit ${server?.name || ""}`} testid="edit-server-modal"
      footer={<><Button onClick={onClose} data-testid="edit-server-cancel-btn">Cancel</Button><Button variant="primary" onClick={save} data-testid="edit-server-save-btn">Save</Button></>}>
      {hasDomains && <div className="mb-3"><Tabs tabs={[["details", "Details", Settings2], ["domains", "Domains & IPs", Globe], ["ssl", "SSL certificate", ShieldCheck]]} value={tab} onChange={setTab} testid="edit-srv-tabs" /></div>}
      {server && tab === "ssl" && (cur.role === "main" ? <SslCard main={cur} reload={reload} /> : <LbSsl s={cur} reload={reload} />)}
      {server && tab === "domains" && (doms ? <ServerDomains server={cur} list={list} setList={setList} saved={doms.rows} onCheck={recheck} busy={checking} onCert={getCert} certBusy={certBusy}
        cert={lbCert?.st === "active" && lbCert.dom ? { domain: lbCert.dom, enabled: !!cur.ssl_enabled } : null} />
        : <p className="text-[11px] text-slate-500">Loading…</p>)}
      {server && tab === "details" && (
        <div className="grid sm:grid-cols-2 gap-3">
          <Field label="Name"><Input data-testid="edit-srv-name-input" value={f.name || ""} onChange={(e) => setF({ ...f, name: e.target.value })} /></Field>
          <Field label="Max viewers" hint="0 = no limit"><Input data-testid="edit-srv-max-input" type="number" value={f.max_clients ?? 0} onChange={(e) => setF({ ...f, max_clients: Number(e.target.value) })} /></Field>
          {server.role === "main" && <Field label="Public IP" className="sm:col-span-2" hint="Address the load balancers use to reach this server"><Input data-testid="edit-srv-ip-input" value={f.ip || ""} onChange={(e) => setF({ ...f, ip: e.target.value.trim() })} /></Field>}
          <PortFields f={f} setF={setF} proxy={server.role === "proxy"} prefix="edit-srv" />
          {server.role !== "proxy" && <ExtraPortFields f={f} setF={setF} server={server} live={cur?.live} />}
          <p className="sm:col-span-2 text-[11px] text-slate-500" data-testid="edit-srv-port-help">Ports are set per server. A new port opens at once and viewers already watching stay connected. {PORT_HELP[server.role] || ""} Ports below 1024 (80, 443) are allowed.</p>
          {server.role !== "main" && <div className="sm:col-span-2"><Toggle testid="edit-srv-enabled-toggle" checked={!!f.enabled} onChange={(x) => setF({ ...f, enabled: x })} label="Receives viewers" /></div>}
          {server.role === "proxy" && (
            <Field label="Goes out through" className="sm:col-span-2" hint="Optional: this proxy reaches your servers through one of your SOCKS5 / HTTP proxies (Proxies > Channel sources). Viewers still connect to this VPS.">
              <Select data-testid="edit-srv-exit-select" value={f.exit_proxy_id ?? 0} onChange={(e) => setF({ ...f, exit_proxy_id: Number(e.target.value) })}
                options={[{ value: 0, label: "Straight to the servers" }, ...exits.map((x) => ({ value: x.id, label: `${x.name} (${(x.url || "").split(":")[0].toUpperCase()})${x.enabled ? "" : " - disabled"}` }))]} />
            </Field>
          )}
          {server.role === "proxy" && <Field label="Protects" className="sm:col-span-2" hint={PROTECTS_HINT}><ParentPicker rows={rows} value={f.parent_ids || []} onChange={(v) => setF({ ...f, parent_ids: v })} testid="edit-srv-parents" /></Field>}
          {server.role !== "proxy" && <LbFields f={f} setF={setF} />}
          {server.role !== "proxy" && (
            <div className="sm:col-span-2 space-y-1.5" data-testid="edit-srv-proxy-section">
              <Toggle testid="edit-srv-enable-proxy-toggle" checked={!!f.enable_proxy} onChange={(x) => setF({ ...f, enable_proxy: x })} label="Enable proxy" />
              <p className="text-[11px] text-slate-400">Viewers of this server are sent to one of its proxies, picked at random among those online. If none of its proxies is online, playback is refused. Anti-block regions (Proxies > Regions) send the viewers of their countries through their own proxies.</p>
              <p className={cx("text-[11px]", mine.length ? "text-slate-500" : f.enable_proxy ? "text-rose-300" : "text-slate-500")} data-testid="edit-srv-proxy-list">
                {mine.length ? `Proxies: ${mine.map((p) => p.name).join(", ")}` : "No proxy protects this server yet. Add one in Proxies > Add proxy > Install on a VPS."}
              </p>
            </div>
          )}
          <Field label="Notes" className="sm:col-span-2"><Textarea data-testid="edit-srv-notes-input" value={f.notes || ""} onChange={(e) => setF({ ...f, notes: e.target.value })} /></Field>
        </div>
      )}
    </Modal>
  );
}

// Server tools (like XUI): [action, label, what happens, icon, roles]
const SERVER_TOOLS = [
  ["restart_services", "Restart services", { main: "Restarts Valkey, the streaming engine and the panel. Viewers of this server reconnect, the panel is back in a few seconds.",
    lb: "Restarts the streaming engine of this server. Its viewers reconnect within a few seconds." }, RotateCw, ["main", "lb", "proxy"]],
  ["reboot", "Reboot server", { main: "Reboots the whole machine. The panel and every viewer of this server are cut for about a minute.",
    lb: "Reboots the whole machine. Its viewers are cut for about a minute; the engine starts again by itself." }, Power, ["main", "lb", "proxy"]],
  ["update_binaries", "Update binaries", { lb: "Copies the main server's streaming engine to this server. Viewers stay connected when the engine can hand over." }, Package, ["lb", "proxy"]],
  ["reinstall", "Reinstall server", { main: "Runs the installer of the installed version again (repairs files and services). Data, settings and viewers are kept.",
    lb: "Installs everything again over SSH (root password needed)." }, Hammer, ["main", "lb", "proxy"]],
  ["restart_streams", "Restart all channels", { main: "Every channel running on this server restarts.", lb: "Every channel running on this server restarts." }, RefreshCw, ["main", "lb"]],
  ["kill_connections", "Disconnect everyone", { main: "Every viewer of this server is disconnected; players reconnect by themselves.",
    lb: "Every viewer of this server is disconnected; players reconnect by themselves." }, Unplug, ["main", "lb", "proxy"]],
];

function MainActionLog() {
  const [st, setSt] = useState(null);
  usePoll(() => api("/admin/servers/1/action").then(setSt).catch(() => {}), 3000);
  if (!st || (!st.status && !st.pending)) return null;
  const s = st.status || {};
  return (
    <div className="space-y-1.5" data-testid="main-action-status">
      <div className="text-[11px] font-mono text-slate-400">{st.pending ? "Waiting for the server helper…" : `Last tool: ${s.action || "?"} · ${s.state || "?"}${s.at ? ` · ${fmt.dateTime(s.at * 1000)}` : ""}`}{s.error ? ` · ${s.error}` : ""}</div>
      {st.log && <pre className="max-h-48 overflow-y-auto rounded-md bg-black/40 border border-white/10 p-2 text-[10px] font-mono text-slate-300 whitespace-pre-wrap" data-testid="main-action-log">{st.log}</pre>}
    </div>
  );
}

function ServerTools({ server, onClose, onReinstall, onLog }) {
  const toast = useToast();
  const [ask, setAsk] = useState(null);
  const [busy, setBusy] = useState(false);
  if (!server) return null;
  const role = server.role === "main" ? "main" : "lb";
  const tools = SERVER_TOOLS.filter((t) => t[4].includes(server.role));
  const run = async (t) => {
    if (t[0] === "reinstall" && role !== "main") { setAsk(null); onClose(); onReinstall(server); return; }
    setBusy(true);
    try {
      const r = await api(`/admin/servers/${server.id}/action`, { method: "POST", body: { action: t[0] } });
      toast(r.message || "Done");
      if (role !== "main" && ["restart_services", "reboot", "update_binaries"].includes(t[0])) { onClose(); onLog(server.id); }
    } catch (e) { toast(e.message, "err"); }
    setBusy(false); setAsk(null);
  };
  return (
    <Modal open onClose={onClose} title={`Server tools · ${server.name}`} testid="server-tools-modal">
      <div className="grid sm:grid-cols-2 gap-2">
        {tools.map((t) => {
          const Icon = t[3];
          return (
            <button key={t[0]} onClick={() => setAsk(t)} data-testid={`server-tool-${t[0]}`}
              className="text-left p-3 rounded-md border border-white/10 hover:border-blue-400/40 hover:bg-blue-500/5 transition-colors">
              <div className="flex items-center gap-2 text-xs font-semibold text-slate-200"><Icon className="w-3.5 h-3.5 text-blue-300" />{t[1]}</div>
              <div className="mt-1 text-[11px] text-slate-500 leading-snug">{t[2][role] || t[2].lb}</div>
            </button>
          );
        })}
      </div>
      {role === "main" && <div className="mt-4"><MainActionLog /></div>}
      <Confirm open={!!ask} title={ask?.[1] || ""} busy={busy} onCancel={() => setAsk(null)} onConfirm={() => run(ask)}
        message={`${server.name}: ${ask ? ask[2][role] || ask[2].lb : ""}`} />
    </Modal>
  );
}

function LogModal({ id, onClose }) {
  const [s, setS] = useState(null);
  const box = useRef(null);
  usePoll(() => { if (id) api(`/admin/servers/${id}`).then(setS).catch(() => {}); }, 2000, [id]);
  useEffect(() => { if (box.current) box.current.scrollTop = box.current.scrollHeight; }, [s?.install_log]);
  return (
    <Modal open={!!id} onClose={() => { setS(null); onClose(); }} title={`Installation log · ${s?.name || ""}`} wide testid="server-log-modal">
      <div className="flex items-center gap-2 mb-2"><Status value={s?.status || "pending"} testid="server-log-status" /><span className="text-[11px] font-mono text-slate-500">{s?.ip}</span></div>
      <pre ref={box} data-testid="server-install-log" className="h-80 overflow-y-auto rounded-md bg-black/40 border border-white/10 p-3 text-[11px] font-mono text-slate-300 whitespace-pre-wrap">{s?.install_log || "Waiting…"}</pre>
    </Modal>
  );
}

// view="proxies": the VPS proxy part, embedded in the Proxies page (addTick opens "Add proxy")
export default function Servers({ view, addTick }) {
  const px = view === "proxies";
  const toast = useToast();
  const [rows, setRows] = useState([]);
  const [add, setAdd] = useState(null);
  const addLink = useUrlAction("new");
  useEffect(() => { if (addLink && !px) setAdd({}); }, [addLink]); // eslint-disable-line react-hooks/exhaustive-deps
  const [edit, setEdit] = useState(null);
  const [log, setLog] = useState(null);
  const [del, setDel] = useState(null);
  const [tools, setTools] = useState(null);
  const [allAct, setAllAct] = useState(null);
  const [allBusy, setAllBusy] = useState(false);
  const load = () => api("/admin/servers").then(setRows).catch((e) => toast(e.message, "err"));
  const runAll = async () => {
    setAllBusy(true);
    try {
      const r = await api("/admin/servers/all/action", { method: "POST", body: { action: allAct } });
      const mainErr = r.main && r.main !== "ok";
      toast(`${allAct === "update_binaries" ? "Update" : "Restart"} started on ${r.servers} server(s)${mainErr ? ` · main: ${r.main}` : ""}`, mainErr ? "err" : undefined);
    } catch (e) { toast(e.message, "err"); }
    setAllBusy(false); setAllAct(null);
  };
  usePoll(load, 4000);
  const main = rows.find((r) => r.role === "main");
  const lbs = rows.filter((r) => r.role === "lb");
  const proxies = rows.filter((r) => r.role === "proxy");
  const nameOf = (id) => rows.find((r) => r.id === id)?.name || `#${id}`;
  const update = async (s) => { try { await api(`/admin/servers/${s.id}/update`, { method: "POST" }); toast(`Updating ${s.name}`); setLog(s.id); } catch (e) { toast(e.message, "err"); } };
  const remove = async (force) => {
    try { await api(`/admin/servers/${del.id}`, { method: "DELETE", query: force ? { force: 1 } : {} }); toast(`${del.name} removed`); setDel(null); load(); }
    catch (e) { toast(e.message, "err"); setDel({ ...del, failed: true }); }
  };
  useEffect(() => { if (addTick) setAdd({ kind: "proxy", relay: !!addTick.relay }); }, [addTick]);
  return (
    <div className={cx("space-y-4", !px && "rise")} data-testid={px ? "proxy-servers-panel" : "servers-page"}>
      {!px && (
        <PageHead title="Servers" sub="Main server, domain & SSL and load balancers. Pick the servers of each channel in Live Streams. Proxies are in the Proxies menu.">
          <IconBtn icon={RefreshCw} title="Refresh" onClick={load} data-testid="servers-refresh-btn" className="h-8 w-8" />
          <Button icon={Package} onClick={() => setAllAct("update_binaries")} data-testid="update-all-binaries-btn">Update all binaries</Button>
          <Button icon={RotateCw} onClick={() => setAllAct("restart_services")} data-testid="restart-all-services-btn">Restart all services</Button>
          <Button variant="primary" icon={Plus} onClick={() => setAdd({})} data-testid="add-server-btn">Add load balancer</Button>
        </PageHead>
      )}
      {px && <p className="text-[11px] text-slate-400" data-testid="proxy-servers-help">A VPS proxy is placed in front of your main server or load balancers: when "Enable proxy" is on for a server, its viewers are sent to one of its proxies (picked at random among those online) and never see the server's address. If none is online, playback is refused. Anti-block regions (Regions tab): only the viewers of some countries go through proxies.</p>}

      {!px && main && (
        <Shell st={online(main) ? "online" : "offline"} testid="main-server-card">
          <Head s={main} icon={Server}
            name={<span className="font-mono text-sm font-semibold text-slate-100 truncate" data-testid="main-server-name">{main.name}</span>}
            lines={<>
              <div className="text-xs font-mono text-slate-400" data-testid="main-server-addr">{main.ip || "IP not set"}:{httpPort(main)} <span className="text-slate-600">·</span> panel + streaming</div>
              <DomainLine s={main} testid="main-server-domain" />
              <PortWarn s={main} />
            </>}
            badges={<>
              <ProxyBadge s={main} rows={rows} /><Status value={online(main) ? "online" : "offline"} testid="main-server-status" />
              <div className="flex items-center gap-0.5 p-0.5 ml-1 rounded-lg bg-white/[0.03] border border-white/[0.06]">
                <IconBtn icon={Wrench} title="Server tools" onClick={() => setTools(main)} data-testid="main-server-tools-btn" />
                <IconBtn icon={Pencil} title="Edit" onClick={() => setEdit({ s: main })} data-testid="main-server-edit-btn" />
              </div>
            </>} />
          <div className="pl-5 pr-4 sm:pr-5 py-4 bg-black/15"><Load s={main} wide /></div>
          <CertRow s={main} onManage={() => setEdit({ s: main, tab: "ssl" })} />
        </Shell>
      )}

      {!px && <>
      <div className="flex items-center justify-between pt-2">
        <h2 className="font-mono text-sm font-semibold">Load balancers <span className="text-slate-500">({lbs.length})</span></h2>
        {lbs.length > 0 && <span className="text-[11px] font-mono text-slate-500" data-testid="lb-online-count"><span className="text-emerald-300">{lbs.filter(online).length}</span> / {lbs.length} online</span>}
      </div>
      {lbs.length === 0 && (
        <div className="p-10 rounded-xl bg-surface/50 border border-dashed border-white/15 flex flex-col items-center text-center gap-3" data-testid="no-lb">
          <div className="w-11 h-11 rounded-lg grid place-items-center border border-white/10 bg-slate-800/60 text-slate-400"><Server className="w-5 h-5" /></div>
          <div className="font-mono text-sm font-semibold text-slate-300">No load balancer yet</div>
          <p className="text-xs text-slate-500 max-w-md">Add one with its IP and root password, or with a one-line command: everything is installed automatically.</p>
          <Button variant="primary" icon={Plus} onClick={() => setAdd({})} data-testid="no-lb-add-btn">Add load balancer</Button>
        </div>
      )}
      <div className="grid lg:grid-cols-2 gap-4 items-start">
        {lbs.map((s) => (
          <Shell key={s.id} st={srvStatus(s)} testid={`lb-card-${s.id}`}>
            <Head s={s} icon={Server}
              name={<span className="font-mono text-sm font-semibold text-slate-100 truncate" data-testid={`lb-name-${s.id}`}>{s.name}</span>}
              lines={<>
                <div className="text-xs font-mono text-slate-400" data-testid={`lb-addr-${s.id}`}>{s.ip}:{httpPort(s)} <span className="text-slate-600">·</span> {s.streams_assigned} channel(s){!s.enabled && " · not receiving viewers"}</div>
                <DomainLine s={s} testid={`lb-domain-${s.id}`} />
                <PortWarn s={s} />
              </>}
              badges={<><HealthBadge s={s} /><LinkBadge s={s} /><ProxyBadge s={s} rows={rows} /><Status value={srvStatus(s)} testid={`lb-status-${s.id}`} /></>} />
            <div className="pl-5 pr-4 sm:pr-5 py-4 bg-black/15"><Load s={s} /></div>
            <CertRow s={s} onManage={() => setEdit({ s, tab: "ssl" })} />
            <Foot s={s} p="lb" onLog={() => setLog(s.id)} onTools={() => setTools(s)} onUpdate={() => update(s)} onEdit={() => setEdit({ s })} onDel={() => setDel(s)} />
          </Shell>
        ))}
      </div>
      </>}

      {px && <>
      <Card className="p-4 space-y-1" data-testid="proxy-targets-card">
        <h2 className="font-mono text-sm font-semibold pb-1">Protected servers</h2>
        {rows.filter((r) => r.role !== "proxy").map((s) => (
          <div key={s.id} className="flex flex-wrap items-center justify-between gap-2 border-t border-white/5 pt-2" data-testid={`proxy-target-${s.id}`}>
            <div className="min-w-0">
              <div className="font-mono text-xs truncate" data-testid={`proxy-target-name-${s.id}`}>{s.name}</div>
              <div className="text-[11px] font-mono text-slate-500">{s.role === "main" ? "main server" : "load balancer"}</div>
            </div>
            <div className="flex items-center gap-2">
              {s.enable_proxy ? <ProxyBadge s={s} rows={rows} /> : <span className="text-[11px] font-mono text-slate-500" data-testid={`proxy-target-off-${s.id}`}>Enable proxy: off</span>}
              <IconBtn icon={Pencil} title="Edit (Enable proxy)" onClick={() => setEdit({ s })} data-testid={`proxy-target-edit-${s.id}`} />
            </div>
          </div>
        ))}
      </Card>

      <div className="flex items-center justify-between pt-2">
        <h2 className="font-mono text-sm font-semibold">VPS proxies <span className="text-slate-500">({proxies.length})</span></h2>
      </div>
      {proxies.length === 0 && (
        <Card className="p-6 text-center" data-testid="no-proxy">
          <p className="text-xs text-slate-400">No VPS proxy yet. Add one with "Add proxy" > "Install on a VPS", then turn on "Enable proxy" on the servers to protect.</p>
        </Card>
      )}
      <div className="grid lg:grid-cols-2 gap-4 items-start">
        {proxies.map((s) => (
          <Shell key={s.id} st={srvStatus(s)} testid={`proxy-card-${s.id}`}>
            <Head s={s} icon={Shield}
              name={<span className="font-mono text-sm font-semibold text-slate-100 truncate" data-testid={`proxy-name-${s.id}`}>{s.name}</span>}
              lines={<>
                <div className="text-xs font-mono text-slate-400" data-testid={`proxy-parents-${s.id}`}>{s.ip}:{httpPort(s)} <span className="text-slate-600">·</span> protects {(s.parent_ids || []).map(nameOf).join(", ") || "nothing (anti-block regions only)"}{s.exit_proxy_id ? " · goes out through a SOCKS5 / HTTP proxy" : ""}{!s.enabled && " · not receiving viewers"}</div>
                <PortWarn s={s} />
              </>}
              badges={<><HealthBadge s={s} /><Status value={srvStatus(s)} testid={`proxy-status-${s.id}`} /></>} />
            <div className="pl-5 pr-4 sm:pr-5 py-4 bg-black/15"><Load s={s} /></div>
            <Foot s={s} p="proxy" onLog={() => setLog(s.id)} onTools={() => setTools(s)} onUpdate={() => update(s)} onEdit={() => setEdit({ s })} onDel={() => setDel(s)} />
          </Shell>
        ))}
      </div>
      </>}

      <AddServer open={!!add} server={add?.server} kind={add?.kind} relay={!!add?.relay} rows={rows} onClose={() => setAdd(null)} onCreated={(r) => { setAdd(null); load(); setLog(r.id); }} />
      <EditServer server={edit?.s} startTab={edit?.tab} rows={rows} reload={load} onClose={() => setEdit(null)} onSaved={() => { setEdit(null); load(); }} />
      <LogModal id={log} onClose={() => setLog(null)} />
      <ServerTools server={tools} onClose={() => setTools(null)} onReinstall={(s) => setAdd({ server: s })} onLog={setLog} />
      <Confirm open={!!allAct} busy={allBusy} title={allAct === "update_binaries" ? "Update all binaries" : "Restart all services"} onCancel={() => setAllAct(null)} onConfirm={runAll}
        message={allAct === "update_binaries" ? "Every load balancer and proxy gets the main server's streaming engine. Viewers stay connected when the engine can hand over."
          : "The streaming engine of every load balancer and proxy restarts, then the main server's services. Viewers reconnect within a few seconds."} />
      <Confirm open={!!del} title={del?.role === "proxy" ? "Remove proxy" : "Remove load balancer"} onCancel={() => setDel(null)}
        message={del?.failed ? `"${del?.name}" could not be reached over SSH. Remove it from the panel anyway? (the service stays on that server)` : `Uninstall the streaming engine from "${del?.name}" and remove it? Its channels stay on the other servers.`}
        onConfirm={() => remove(!!del?.failed)} />
    </div>
  );
}
