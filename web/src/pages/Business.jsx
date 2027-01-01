import { useState } from "react";
import { ResellerApiKey } from "./ApiKeys";
import { Clapperboard, Coins, Film, History, Link2, CalendarPlus, KeyRound, Layers, Lock, Radio, StickyNote } from "lucide-react";
import { addMonths, api, fmt, lineStatus } from "../api";
import { useAuth } from "../App";
import ResourcePage, { useLookups } from "../Resource";
import { BouquetOrder, Button, CopyBtn, Field, Go, IconBtn, Input, Modal, Select, Status, Textarea, useCopy, useToast } from "../ui";
import { RefundBtn } from "./Support";
import { ExtendModal } from "../ExtendLine";
import { PlaylistModal, ResellerDomain, playlistOptions } from "./Domains";
import { CountrySelect, countryName } from "../countries";

export const FORMATS = [{ value: "ts", label: "MPEG-TS" }, { value: "m3u8", label: "HLS" }];
// Resellers > Their own domain: "tv.example.com" or a full address
export const dnsBase = (d) => { const x = d.trim().replace(/\/+$/, ""); return /:\/\//.test(x) ? x : `http://${x}`; };
export const m3uFor = (base, l) => `${base}/get.php?username=${encodeURIComponent(l.username)}&password=${encodeURIComponent(l.password)}&type=m3u_plus&output=ts`;
export const m3uUrl = (base, l) => m3uFor(l.owner_dns ? dnsBase(l.owner_dns) : base, l);
export const LINE_STATUS = [["online", "Online now"], ["active", "Active"], ["disabled", "Disabled"], ["expired", "Expired"], ["trial", "Trial"], ["ministra", "Ministra (MAG)"], ["expiring", "Expiring soon"]].map(([value, label]) => ({ value, label }));
// Manage Lines: the MAG boxes' lines are on the MAG page only (like XUI)
export const LIST_STATUS = LINE_STATUS.filter((s) => s.value !== "ministra");
export const NO_BOXES = { boxes: "hide" };
// Lock to internet provider: the provider kept from the first connection, with a reset. "Internet provider" shows the
// provider detected from the line's connections (recorded on every connection, like XC VM), visible when editing.
export const ispFields = [
  { key: "_isp_info", label: "Internet provider", type: "custom", render: (v) => (
    <div className="text-sm" data-testid="line-last-isp">
      <span className={v.last_isp || v.last_asn ? "text-slate-200" : "text-slate-500"}>
        {v.last_isp || (v.last_asn ? "Network" : "Not detected yet")}{v.last_asn ? <span className="text-slate-500"> · AS{v.last_asn}</span> : null}
      </span>
      <span className="block text-[10px] text-slate-500">Detected from this line's connections</span>
    </div>) },
  { key: "isp_lock", label: "Lock to provider", type: "toggle", toggleLabel: "Only allow the provider of its first connection" },
  { key: "isp_asn", label: "Locked to", type: "custom", show: (v) => v.isp_lock, render: (v, set) => (
    <div className="flex items-center gap-3 text-sm" data-testid="line-isp-locked">
      <span className={v.isp_asn ? "text-slate-200" : "text-slate-500"}>{v.isp_asn ? `${v.isp_name || "Network"} (AS${v.isp_asn})` : "Recorded at the next connection"}</span>
      {v.isp_asn && <Button variant="ghost" onClick={() => { set("isp_asn", null); set("isp_name", ""); }} data-testid="line-isp-reset-btn">Reset</Button>}
    </div>) },
];
// Forced country (XC VM): viewers from another country are refused; the line no longer follows the allowed countries
export const countryField = { key: "forced_country", label: "Forced country", type: "custom",
  hint: "Viewers from another country are refused. Off = the line follows Settings > Security > Allowed countries. With \"Override country with first connection\" (Settings > Security), a line with 1 connection gets the country of its first connection: choose Off to reset it.",
  render: (v, set) => <CountrySelect value={v.forced_country} onChange={(x) => set("forced_country", x)} testid="field-forced_country" /> };
export const ipField = { key: "lock_ip", label: "Allowed IPs", placeholder: "Optional", hint: "One or more IPs or ranges (CIDR), separated by commas. Empty = any IP." };

const bqField = { key: "bouquet_ids", label: "Bouquets (in order)", type: "custom", render: (v, set, l) => <BouquetOrder options={l?.bouquets || []} value={v.bouquet_ids} onChange={(x) => set("bouquet_ids", x)} testid="field-bouquet_ids" /> };

// Manage Lines > IP / ISP: the newest connection now (country), or the line's last IP and provider in grey
function LineGeo({ r }) {
  const l = r.live;
  const ip = l?.ip || r.last_ip;
  const isp = l ? l.isp : r.last_isp;
  if (!ip) return <span className="text-slate-600" data-testid={`line-geo-${r.id}`}>—</span>;
  return (
    <div className="leading-tight" title={l ? "Watching now" : "Last connection"} data-testid={`line-geo-${r.id}`}>
      <div className="flex items-center gap-1.5">
        <span className={l ? "font-mono text-[11px] text-slate-200" : "font-mono text-[11px] text-slate-500"} data-testid={`line-geo-ip-${r.id}`}>{ip}</span>
        {l?.cc && <span className="px-1 py-px rounded border border-white/10 bg-white/5 font-mono text-[10px] text-slate-300" title={countryName(l.cc)} data-testid={`line-geo-cc-${r.id}`}>{l.cc}</span>}
      </div>
      {isp && <div className="text-[10px] text-slate-500 truncate max-w-[170px]" data-testid={`line-geo-isp-${r.id}`}>{isp}</div>}
    </div>
  );
}

// like XC VM: the line's notes right in the list (first line; the whole note on hover), no box to open
const noteText = (r) => [r.notes?.trim(), r.admin_notes?.trim() && `Admin: ${r.admin_notes.trim()}`].filter(Boolean).join("\n");
export function LineNotes({ r }) {
  const n = r.notes?.trim(), a = r.admin_notes?.trim();
  if (!n && !a) return null;
  return (
    <div className="max-w-[260px] mt-0.5 text-[11px] leading-snug" data-testid={`line-notes-${r.id}`}>
      {n && <div className="text-amber-300/90 truncate" title={n} data-testid={`line-note-text-${r.id}`}>{n.split("\n")[0]}</div>}
      {a && <div className="text-slate-400 truncate" title={a} data-testid={`line-admin-note-text-${r.id}`}><span className="text-slate-500">Admin: </span>{a.split("\n")[0]}</div>}
    </div>
  );
}

// online now (green, at least one connection) or offline (red), like XC VM
export function OnlineDot({ r }) {
  const n = r.active_cons ?? 0;
  return (
    <span className={`inline-block w-2 h-2 rounded-full shrink-0 ${n > 0 ? "bg-emerald-400 shadow-[0_0_6px_rgba(52,211,153,0.8)]" : "bg-rose-500/90"}`}
      title={n > 0 ? `Online: ${n} connection${n > 1 ? "s" : ""} now` : "Offline"} data-online={n > 0 ? "1" : "0"} data-testid={`line-online-${r.id}`} />
  );
}

// Manage Lines > Watching now (XUI): what the line plays now, the newest connections first in the Connections page
const KIND_ICON = { live: Radio, movie: Film, series: Clapperboard, timeshift: History };
const KIND_NAME = { live: "Live", movie: "Movie", series: "Episode", timeshift: "Timeshift" };
function Watching({ r }) {
  const w = r.watching || [];
  if (!w.length) return <span className="text-slate-600" data-testid={`line-watching-${r.id}`}>—</span>;
  const more = Math.max(r.active_cons || 0, w.length) - Math.min(2, w.length);
  return (
    <div className="leading-tight space-y-0.5 max-w-[240px]" data-testid={`line-watching-${r.id}`}>
      {w.slice(0, 2).map((c, i) => { const I = KIND_ICON[c.type] || Radio; return (
        <div key={i} className="flex items-center gap-1.5 min-w-0" title={[`${KIND_NAME[c.type] || c.type}: ${c.name || "?"}`, c.server, fmt.dur(c.secs)].filter(Boolean).join(" · ")} data-testid={`line-watching-${r.id}-${i}`}>
          <I className="w-3 h-3 shrink-0 text-emerald-300" />
          <span className="truncate text-[11px] text-slate-200">{c.name || "—"}</span>
          <span className="shrink-0 font-mono text-[10px] text-slate-500">{fmt.dur(c.secs)}</span>
        </div>); })}
      {more > 0 && <Go to={`/connections?line_id=${r.id}`} testid={`line-watching-more-${r.id}`} className="text-[10px] text-blue-300">+{more} more</Go>}
    </div>
  );
}

function Conns({ r, link }) {
  const n = r.active_cons ?? 0;
  const body = <><span className={n ? "text-emerald-300" : "text-slate-500"}>{n}</span><span className="text-slate-600">/{r.max_connections}</span></>;
  if (!link || !n) return <span className="font-mono" data-testid={`line-conns-${r.id}`}>{body}</span>;
  return <Go to={`/connections?line_id=${r.id}`} testid={`line-conns-${r.id}`} className="font-mono">{body}</Go>;
}

export const lineCols = (showOwner, ownerLink = (r) => (r.owner_id ? `/resellers?open=${r.owner_id}` : null), geo = true) => [
  { key: "username", label: "Username", sort: true, render: (r) => (
    <div className="min-w-0">
      <span className="inline-flex items-center gap-1.5"><OnlineDot r={r} /><span className="font-mono text-blue-300">{r.username}</span><CopyBtn text={r.username} what="Username" testid={`copy-user-${r.id}`} /></span>
      <LineNotes r={r} />
    </div>) },
  { key: "password", label: "Password", render: (r) => <span className="inline-flex items-center gap-1"><span className="font-mono text-slate-400">{r.password}</span><CopyBtn text={r.password} what="Password" testid={`copy-pass-${r.id}`} /></span> },
  { key: "status", label: "Status", render: (r) => (
    <span className="inline-flex items-center gap-1.5"><Status value={lineStatus(r)} testid={`line-status-${r.id}`} />
      {r.is_restreamer && <span className="px-1.5 py-0.5 rounded border border-cyan-500/30 bg-cyan-500/10 text-[10px] font-medium text-cyan-300" title="Restreamer line" data-testid={`line-restreamer-${r.id}`}>Restreamer</span>}
      {r.forced_country && <span className="px-1.5 py-0.5 rounded border border-amber-500/30 bg-amber-500/10 text-[10px] font-mono font-medium text-amber-300" title={`Forced country: ${countryName(r.forced_country)}`} data-testid={`line-country-${r.id}`}>{r.forced_country}</span>}
      {r.admin_locked && !r.enabled && <span className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded border border-rose-500/30 bg-rose-500/10 text-[10px] font-medium text-rose-300" title="Disabled by an administrator: only an administrator can enable it again" data-testid={`line-admin-lock-${r.id}`}><Lock size={10} />Admin lock</span>}</span>) },
  ...(showOwner ? [{ key: "owner_name", label: "Owner", render: (r) => <Go to={ownerLink(r)} testid={`line-owner-${r.id}`} className="text-slate-400">{r.owner_name || "Admin"}</Go> }] : []),
  { key: "package_name", label: "Package", render: (r) => <Go to={showOwner === true && r.package_id ? `/packages?open=${r.package_id}` : null} testid={`line-package-${r.id}`} className="text-slate-400">{r.package_name || "—"}</Go> },
  { key: "expires_at", label: "Expires", sort: true, render: (r) => <span className="font-mono" data-testid={`line-expires-${r.id}`}>{r.expires_at ? fmt.expiry(r.expires_at) : "Never"}</span> },
  { key: "conns", label: "Conn.", render: (r) => <Conns r={r} link={geo} /> },
  ...(geo ? [{ key: "watching", label: "Watching now", render: (r) => <Watching r={r} /> }, { key: "live", label: "IP / ISP", sortKey: "last_ip", render: (r) => <LineGeo r={r} /> }] : []),
  { key: "last_seen", label: "Last seen", render: (r) => <span className="font-mono text-slate-500">{fmt.dateTime(r.last_seen)}</span> },
];

// the line's fields when editing it (Lines, and a MAG / Enigma2 box's line like XUI)
export const adminLineFields = [
  { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Line can connect", full: true },
  { key: "username", label: "Username", placeholder: "Leave empty to generate" },
  { key: "password", label: "Password", placeholder: "Leave empty to generate" },
  { key: "owner_id", label: "Reseller", type: "select", optionsFrom: (l) => (l.resellers || []).map((r) => ({ value: r.id, label: r.name })), placeholder: "Admin (no reseller)" },
  { key: "package_id", label: "Package", type: "custom", full: false, hint: "Sets connections and expiry (new line: from today, changed package: added to the time left). You can still change them.",
    render: (v, set, l) => <PackagePick value={v} set={set} packages={l?.packages || []} /> },
  { key: "expires_at", label: "Expires at", type: "datetime", quick: true, clearLabel: "Never expires", placeholder: "Never expires", hint: "Pick the day in the calendar, or add months in one click. Empty = never expires" },
  { key: "max_connections", label: "Max connections", type: "number" },
  bqField,
  { key: "allowed_formats", label: "Allowed live formats", type: "multiselect", options: FORMATS },
  ipField,
  { key: "lock_ua", label: "Lock to user agent", placeholder: "Optional" },
  ...ispFields,
  countryField,
  { key: "force_server_id", label: "Server", type: "select", placeholder: "Automatic (least loaded)", optionsFrom: (l) => (l.servers || []).map((s) => ({ value: s.id, label: s.name })),
    hint: "Live channels always play from this server when it carries them and is online" },
  { key: "force_proxy", label: "Anti-block", type: "toggle", toggleLabel: "Force proxy", hint: "For a customer blocked by his internet provider: this line always goes through an online proxy of its server (straight to the server when none is online)" },
  { key: "is_trial", label: "Trial", type: "toggle", toggleLabel: "Trial line" },
  { key: "is_restreamer", label: "Restreamer", type: "toggle", toggleLabel: "Restreamer line", hint: "Follows the rules of Settings > Restreamers (several IPs, no anti-flood, no auto-disconnect...)" },
  { key: "contact", label: "Customer contact", placeholder: "Phone, email or Telegram" },
  { key: "notes", label: "Notes", type: "textarea", hint: "The line's reseller sees and edits these notes" },
  { key: "admin_notes", label: "Admin notes", type: "textarea", hint: "Private: resellers never see them" },
];
export const adminLineBody = (f) => { const b = { ...f }; ["owner_name", "owner_dns", "package_name", "active_cons", "last_seen", "last_ip", "last_isp", "last_asn", "_isp_info", "_orig"].forEach((k) => delete b[k]); return b; };

export function Lines() {
  const { info } = useAuth();
  const [lk] = useLookups();
  const copy = useCopy();
  const toast = useToast();
  const [ext, setExt] = useState(null);
  const [links, setLinks] = useState(null);
  return (
    <>
    <ResourcePage testid="lines-page" title="Lines" sub="Subscriber accounts used in TiviMate, IPTV Smarters and other Xtream apps" endpoint="/admin/lines"
      lookups={lk} createLabel="Add line" modalWide bulk={["enable", "disable", "extend", "delete"]} baseQuery={NO_BOXES}
      defaults={{ enabled: true, is_trial: false, is_restreamer: false, max_connections: 1, allowed_formats: ["ts", "m3u8"], bouquet_ids: [], forced_country: "" }}
      toBody={adminLineBody}
      filters={[{ key: "status", label: "Any status", options: LIST_STATUS }, { key: "owner_id", label: "All owners", options: (l) => [{ value: "none", label: "Admin" }, ...(l.resellers || []).map((r) => ({ value: r.id, label: r.name }))] },
        { key: "package_id", label: "All packages", options: (l) => (l.packages || []).map((p) => ({ value: p.id, label: p.name })) }]}
      fields={adminLineFields}
      columns={lineCols(true)}
      rowActions={(r, ctx) => (
        <>
          <NoteBtn line={r} base="/admin" admin onDone={ctx.reload} />
          <IconBtn icon={Link2} title="Playlist (M3U link)" data-testid={`copy-m3u-${r.id}`} onClick={() => {
            const opts = playlistOptions(lk.domains, info.public_url, r.owner_dns && dnsBase(r.owner_dns));
            if (!opts.length) return;
            if (opts.length > 1 || opts[0].https) setLinks({ line: r, opts }); else copy(m3uFor(opts[0].http, r), "M3U link");
          }} />
          <IconBtn icon={CalendarPlus} title="Renew with a package" tone="success" data-testid={`extend-line-${r.id}`} onClick={() => setExt({ line: r, reload: ctx.reload })} />
          {r.owner_id && !r.is_trial && <RefundBtn line={r} base="/admin" onDone={ctx.reload} />}
        </>
      )}
    />
    <ExtendModal line={ext?.line} base="/admin" packages={lk.packages} toast={toast} onClose={() => setExt(null)} onDone={() => { ext.reload(); setExt(null); }} />
    <PlaylistModal title={links ? `Playlist of ${links.line.username}` : ""} opts={links?.opts} urlFor={(b) => (links ? m3uFor(b, links.line) : "")} onClose={() => setLinks(null)} />
    </>
  );
}

// like XC VM: the line's note from the list (in colour when there is one), read and changed without opening the line.
// Admins also get the private admin note; resellers only the note of their line
export function NoteBtn({ line, base, admin, onDone }) {
  const [open, setOpen] = useState(false);
  const has = !!(line.notes?.trim() || (admin && line.admin_notes?.trim()));
  return (
    <>
      <IconBtn icon={StickyNote} title={has ? noteText(admin ? line : { notes: line.notes }) : "No note yet"} data-testid={`line-note-btn-${line.id}`} data-has-note={has ? "1" : "0"} onClick={() => setOpen(true)}
        className={has ? "!text-amber-300 bg-amber-500/10 hover:bg-amber-500/20" : "opacity-40 hover:opacity-100"} />
      {open && <NoteModal line={line} base={base} admin={admin} onClose={() => setOpen(false)} onDone={onDone} />}
    </>
  );
}

function NoteModal({ line, base, admin, onClose, onDone }) {
  const toast = useToast();
  const [v, setV] = useState({ notes: line.notes || "", admin_notes: line.admin_notes || "" });
  const [busy, setBusy] = useState(false);
  const save = async () => {
    setBusy(true);
    try {
      await api(`${base}/lines/${line.id}`, { method: "PUT", body: admin ? v : { notes: v.notes } });
      toast("Note saved");
      onDone?.();
      onClose();
    } catch (e) { toast(e.message, "err"); setBusy(false); }
  };
  return (
    <Modal open onClose={onClose} title={`Note · ${line.username}`} testid="line-note-modal"
      footer={<><Button onClick={onClose} data-testid="line-note-cancel">Cancel</Button><Button variant="primary" loading={busy} onClick={save} data-testid="line-note-save">Save</Button></>}>
      <div className="space-y-4">
        <Field label="Note" hint={admin ? "The line's reseller sees and edits it" : undefined}>
          <Textarea rows={5} autoFocus value={v.notes} onChange={(e) => setV({ ...v, notes: e.target.value })} placeholder="Customer name, phone, anything to remember…" data-testid="line-note-input" />
        </Field>
        {admin && (
          <Field label="Admin note" hint="Private: resellers never see it">
            <Textarea rows={4} value={v.admin_notes} onChange={(e) => setV({ ...v, admin_notes: e.target.value })} data-testid="line-admin-note-input" />
          </Field>
        )}
      </div>
    </Modal>
  );
}

// expiry given by a package: from now, or added to the time left of base (an existing line's expiry)
export const packageExpiry = (p, base) => {
  const from = Math.max(Date.now(), base ? new Date(base).getTime() : 0);
  return new Date(p.is_trial ? from + p.trial_hours * 3600e3 : addMonths(from, p.duration_months || 0) + (p.duration_days || 0) * 86400e3).toISOString();
};

// a package lasts N calendar months (31, 30, 29 or 28 days each) or N days
function DurationPick({ v, set }) {
  const unit = v._unit || (!v.duration_months && v.duration_days > 0 ? "days" : "months");
  const n = unit === "months" ? v.duration_months : v.duration_days;
  const put = (num, u) => { const x = Math.max(0, parseInt(num, 10) || 0); set("_unit", u); set("duration_months", u === "months" ? x : 0); set("duration_days", u === "months" ? 0 : x); };
  return (
    <div className="flex gap-2 max-w-xs">
      <Input type="number" min="1" className="w-24" value={n || ""} onChange={(e) => put(e.target.value, unit)} data-testid="field-duration-value" />
      <Select value={unit} onChange={(e) => put(n, e.target.value)} data-testid="field-duration-unit" options={[{ value: "months", label: "Months" }, { value: "days", label: "Days" }]} />
    </div>
  );
}

// choosing a package fills the connections and the expiry; going back to the line's own package restores its values
function PackagePick({ value, set, packages }) {
  const pick = (raw) => {
    const id = raw === "" ? null : Number(raw);
    const o = value._orig ?? { package_id: value.package_id ?? null, max_connections: value.max_connections, expires_at: value.expires_at ?? null, bouquet_ids: value.bouquet_ids ?? [], forced_country: value.forced_country || "", is_trial: !!value.is_trial };
    const p = packages.find((x) => x.id === id);
    set("_orig", o);
    set("package_id", id);
    if (!p) return;
    const back = value.id && id === o.package_id;
    set("max_connections", back ? o.max_connections : p.max_connections);
    // a package always implies an expiry: never restore/leave a line with a package but no expiry (unlimited access)
    set("expires_at", (back ? o.expires_at : packageExpiry(p, value.id ? o.expires_at : null)) || packageExpiry(p, null));
    // pre-check the package's default bouquets (admin can still add/remove); none set -> all of the package's bouquets
    set("bouquet_ids", back ? o.bouquet_ids : (p.default_bouquet_ids?.length ? p.default_bouquet_ids : (p.bouquet_ids || [])));
    // the package's forced country (XC VM)
    set("forced_country", back || !p.forced_country ? o.forced_country : p.forced_country);
    // a trial line given a paid package becomes a paid line (and a trial package makes it a trial)
    set("is_trial", back ? o.is_trial : !!p.is_trial);
  };
  return <Select data-testid="field-package_id" value={value.package_id ?? ""} placeholder="— None —" onChange={(e) => pick(e.target.value)}
    options={packages.map((p) => ({ value: p.id, label: `${p.name} · ${fmt.pkgDur(p)} · ${p.max_connections} conn.` }))} />;
}

// credits this reseller pays per package; empty = the package's normal price
function PackagePrices({ value, onChange, packages }) {
  const v = value || {};
  const paid = packages.filter((p) => !p.is_trial);
  const put = (id, x) => { const n = { ...v }; if (x === "") delete n[id]; else n[id] = Math.max(0, Number(x)); onChange(n); };
  if (!paid.length) return <p className="text-xs text-slate-500">No paid package yet</p>;
  return (
    <div className="rounded-md border border-white/10 divide-y divide-white/5" data-testid="reseller-package-prices">
      {paid.map((p) => (
        <div key={p.id} className="flex items-center gap-3 px-3 py-2">
          <span className="flex-1 text-sm text-slate-300 truncate">{p.name}</span>
          <span className="text-[11px] text-slate-500 font-mono">normal {fmt.credits(p.credit_cost)}</span>
          <div className="w-28 shrink-0"><Input type="number" min="0" step="0.01" placeholder="Normal" value={v[p.id] ?? ""} onChange={(e) => put(p.id, e.target.value)} data-testid={`reseller-price-${p.id}`} /></div>
        </div>
      ))}
    </div>
  );
}

function CreditsModal({ r, onClose, onDone }) {
  const toast = useToast();
  const [amt, setAmt] = useState("");
  const [reason, setReason] = useState("");
  const [busy, setBusy] = useState(false);
  const go = async (sign) => {
    const n = Number(amt);
    if (!n || n <= 0) return toast("Enter a positive amount", "err");
    setBusy(true);
    try {
      const x = await api(`/admin/resellers/${r.id}/credits`, { method: "POST", body: { amount: sign * n, reason: reason || (sign > 0 ? "Credits added by admin" : "Credits removed by admin") } });
      toast(`New balance: ${fmt.credits(x.credits)} credits`);
      onDone();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Modal open={!!r} onClose={onClose} title={`Credits · ${r?.username}`} testid="credits-modal"
      footer={<><Button variant="danger" loading={busy} onClick={() => go(-1)} data-testid="credits-remove-btn">Remove</Button><Button variant="success" loading={busy} onClick={() => go(1)} data-testid="credits-add-btn">Add credits</Button></>}>
      <div className="rounded-md bg-side border border-white/10 p-3 flex items-center justify-between">
        <span className="text-xs text-slate-400">Current balance</span>
        <span className="font-mono text-lg font-bold text-emerald-300" data-testid="credits-balance">{fmt.credits(r?.credits)}</span>
      </div>
      <Field label="Amount"><Input data-testid="credits-amount-input" type="number" min="0" step="0.5" value={amt} onChange={(e) => setAmt(e.target.value)} placeholder="e.g. 10" /></Field>
      <Field label="Reason"><Input data-testid="credits-reason-input" value={reason} onChange={(e) => setReason(e.target.value)} placeholder="e.g. Payment received" /></Field>
    </Modal>
  );
}

export function Resellers() {
  const [lk] = useLookups();
  const [cr, setCr] = useState(null);
  const [rk, setRk] = useState(0);
  return (
    <>
      <ResourcePage testid="resellers-page" title="Resellers" sub="Resellers and their sub-resellers buy lines with credits; their group decides what they can do" endpoint="/admin/resellers" createLabel="Add reseller" reloadKey={rk}
        lookups={lk} defaults={{ enabled: true, group_id: 2, parent_id: null }}
        toBody={(f) => { const b = { ...f }; ["credits", "line_count", "active_lines", "last_login", "role", "group_name", "parent_name", "sub_count", "max_trials_per_day"].forEach((k) => delete b[k]); if (!b.password) delete b.password; return b; }}
        toForm={(r) => ({ ...r, password: "" })}
        filters={[{ key: "enabled", label: "Any state", options: [{ value: "true", label: "Enabled" }, { value: "false", label: "Disabled" }] },
          { key: "group_id", label: "All groups", options: (l) => (l.groups || []).filter((g) => !g.is_admin).map((g) => ({ value: g.id, label: g.name })) },
          { key: "parent_id", label: "All owners", options: (l) => [{ value: "none", label: "Admin (top level)" }, ...(l.resellers || []).map((r) => ({ value: r.id, label: r.name }))] }]}
        fields={[
          { key: "username", label: "Username", required: true },
          { key: "password", label: "Password", hint: "At least 6 characters. Leave empty to keep the current password." },
          { key: "email", label: "Email" },
          { key: "group_id", label: "Group", type: "select", placeholder: "Choose a group…", optionsFrom: (l) => (l.groups || []).filter((g) => !g.is_admin).map((g) => ({ value: g.id, label: g.name })) },
          { key: "parent_id", label: "Owner", type: "select", placeholder: "None (main reseller)", hint: "Make it a sub-reseller of another reseller",
            optionsFrom: (l, v) => { const rs = l.resellers || []; const below = new Set(v.id ? [v.id] : []);
              for (let grew = true; grew;) { grew = false; rs.forEach((r) => { if (r.parent_id && below.has(r.parent_id) && !below.has(r.id)) { below.add(r.id); grew = true; } }); }
              return rs.filter((r) => !below.has(r.id)).map((r) => ({ value: r.id, label: r.name })); } },
          { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Can sign in" },
          { key: "can_set_forced_country", label: "Forced country", type: "toggle", toggleLabel: "Can set forced country", hint: "Like XC VM: this reseller chooses the country of a line when its package does not set one" },
          { key: "api_key_ui", label: "API key (Trial / Line API)", type: "custom", full: true, render: (v) => <ResellerApiKey id={v.id} /> },
          { key: "dns", label: "Their own domain", type: "custom", render: (v, set, l) => <ResellerDomain value={v.dns} onChange={(x) => set("dns", x)} domains={l?.domains} />,
            hint: "Written in the links and apps of their lines (not of their sub-resellers). Pick one of your domains or type theirs: pointed to the server, behind Cloudflare or a reverse proxy. Empty = the panel's default domain." },
          { key: "package_prices", label: "Their package prices", type: "custom", render: (v, set, l) => <PackagePrices value={v.package_prices} onChange={(x) => set("package_prices", x)} packages={l?.packages || []} /> },
          { key: "notes", label: "Notes", type: "textarea" },
        ]}
        columns={[
          { key: "username", label: "Username", sort: true, render: (r) => <span className="font-mono text-blue-300">{r.username}</span> },
          { key: "credits", label: "Credits", sort: true, render: (r) => <span className="font-mono text-emerald-300" data-testid={`reseller-credits-${r.id}`}>{fmt.credits(r.credits)}</span> },
          { key: "lines", label: "Lines", sortKey: "active_lines", render: (r) => <Go to={`/lines?owner_id=${r.id}`} testid={`reseller-lines-${r.id}`} className="font-mono">{r.active_lines}<span className="text-slate-600">/{r.line_count}</span></Go> },
          { key: "group_name", label: "Group", render: (r) => <span data-testid={`reseller-group-${r.id}`}>{r.group_name || "—"}</span> },
          { key: "parent_name", label: "Owner", render: (r) => <Go to={r.parent_id ? `/resellers?open=${r.parent_id}` : null} testid={`reseller-owner-${r.id}`} className="text-slate-400">{r.parent_name || "—"}</Go> },
          { key: "sub_count", label: "Subs", render: (r) => <span className="font-mono text-slate-400">{r.sub_count}</span> },
          { key: "enabled", label: "State", render: (r) => <Status value={r.enabled ? "enabled" : "disabled"} /> },
          { key: "last_login", label: "Last login", render: (r) => <span className="font-mono text-slate-500">{fmt.dateTime(r.last_login)}</span> },
        ]}
        rowActions={(r) => <IconBtn icon={Coins} title="Manage credits" tone="success" data-testid={`reseller-credits-btn-${r.id}`} onClick={() => setCr(r)} />}
      />
      <CreditsModal r={cr} onClose={() => setCr(null)} onDone={() => { setCr(null); setRk((x) => x + 1); }} />
    </>
  );
}

export function Packages() {
  const [lk] = useLookups();
  return (
    <ResourcePage testid="packages-page" title="Packages" sub="What resellers can sell: duration, connections, bouquets and credit price" endpoint="/admin/packages" lookups={lk} createLabel="Add package"
      defaults={{ enabled: true, is_trial: false, duration_months: 1, duration_days: 0, trial_hours: 24, max_connections: 1, credit_cost: 1, allowed_formats: ["ts", "m3u8"], bouquet_ids: [], default_bouquet_ids: [], forced_country: "" }}
      fields={[
        { key: "name", label: "Name", required: true },
        { key: "is_trial", label: "Trial package", type: "toggle", toggleLabel: "Free trial (no credits)" },
        { key: "duration_months", label: "Duration", type: "custom", show: (v) => !v.is_trial, render: (v, set) => <DurationPick v={v} set={set} />,
          hint: "Months are calendar months: renewing 1 month gives the same day next month (31, 30, 29 or 28 days). The last day of a month stays the last day." },
        { key: "trial_hours", label: "Trial length (hours)", type: "number", show: (v) => v.is_trial },
        { key: "credit_cost", label: "Credit cost", type: "number", step: "0.01", show: (v) => !v.is_trial },
        { key: "max_connections", label: "Max connections", type: "number" },
        bqField,
        { key: "default_bouquet_ids", label: "Pre-checked by default on new lines", type: "custom", full: true,
          hint: "When a line uses this package, these bouquets start checked for you and your resellers; the package's other bouquets stay available to add. Leave empty = all of them.",
          render: (v, set, l) => <BouquetOrder options={(l?.bouquets || []).filter((b) => (v.bouquet_ids || []).includes(b.id))} value={(v.default_bouquet_ids || []).filter((id) => (v.bouquet_ids || []).includes(id))} onChange={(x) => set("default_bouquet_ids", x)} testid="field-default_bouquet_ids" /> },
        { key: "allowed_formats", label: "Allowed live formats", type: "multiselect", options: FORMATS },
        { key: "forced_country", label: "Forced country", type: "custom", render: (v, set) => <CountrySelect value={v.forced_country} onChange={(x) => set("forced_country", x)} testid="field-package-forced_country" />,
          hint: "Like XC VM: the lines created or renewed with this package get this country and resellers cannot change it. Off = the line keeps its own (resellers allowed to set one choose it)." },
        { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Visible to resellers" },
      ]}
      columns={[
        { key: "name", label: "Name", render: (r) => <span className="font-medium">{r.name}</span> },
        { key: "type", label: "Type", sortKey: "is_trial", render: (r) => <Status value={r.is_trial ? "trial" : "active"} label={r.is_trial ? "Trial" : "Paid"} /> },
        { key: "duration", label: "Duration", sortKey: "duration_months", render: (r) => <span className="font-mono" data-testid={`package-duration-${r.id}`}>{fmt.pkgDur(r)}</span> },
        { key: "max_connections", label: "Connections", render: (r) => <span className="font-mono">{r.max_connections}</span> },
        { key: "credit_cost", label: "Cost", render: (r) => <span className="font-mono text-emerald-300">{r.is_trial ? "Free" : fmt.credits(r.credit_cost)}</span> },
        { key: "bouquets", label: "Bouquets", sortKey: "bouquet_ids", render: (r) => <span className="font-mono text-slate-400">{(r.bouquet_ids || []).length}</span> },
        { key: "forced_country", label: "Country", render: (r) => <span className="font-mono text-slate-400" title={countryName(r.forced_country)} data-testid={`package-country-${r.id}`}>{r.forced_country || "—"}</span> },
        { key: "enabled", label: "State", render: (r) => <Status value={r.enabled ? "enabled" : "disabled"} /> },
      ]}
    />
  );
}

const PX_TYPES = [{ value: "socks5", label: "SOCKS5" }, { value: "http", label: "HTTP" }];
const dec = (x) => { try { return decodeURIComponent(x); } catch { return x; } };
const pxParse = (url) => {
  try {
    const u = new URL(url);
    return { type: u.protocol.startsWith("socks") ? "socks5" : "http", host: u.hostname, port: u.port ? Number(u.port) : null, username: dec(u.username), password: dec(u.password) };
  } catch { return { type: "http", host: "", port: null, username: "", password: "" }; }
};
const pxUrl = ({ type, host, port, username, password }) => {
  const h = (host || "").trim();
  if (!h || !port) throw new Error("Host and port are required");
  const auth = username ? `${encodeURIComponent(username)}${password ? ":" + encodeURIComponent(password) : ""}@` : "";
  return `${type === "socks5" ? "socks5" : "http"}://${auth}${h}:${port}`;
};

const groupName = (l, id) => (l.proxy_groups || []).find((g) => g.id === id)?.name || `group ${id}`;

// proxy groups: a channel keeps its proxy; when it fails, the other proxies of its group take over (Settings > Streaming)
function ProxyGroups({ lookups, reloadKey, onChange }) {
  return (
    <ResourcePage testid="proxy-groups-page" compact title="Proxy groups" endpoint="/admin/proxy_groups" lookups={lookups} reloadKey={reloadKey} onLoad={onChange}
      sub="A channel keeps its own proxy; when that proxy fails, the other proxies of its group take over (Settings > Streaming > Proxy failover). A proxy in no group has no backup."
      createLabel="Add group" defaults={{ proxy_ids: [] }} bulk={["delete"]}
      fields={[
        { key: "name", label: "Name", required: true, placeholder: "RO / ES" },
        { key: "proxy_ids", label: "Proxies in this group", type: "multiselect", full: true, hint: "A proxy is in one group at most: ticking it here moves it out of its other group.",
          optionsFrom: (l, v) => (l.proxies || []).map((p) => ({ value: p.id, label: p.group_id && p.group_id !== v.id ? `${p.name} (now in ${groupName(l, p.group_id)})` : p.name })) },
        { key: "notes", label: "Notes", type: "textarea" },
      ]}
      columns={[
        { key: "name", label: "Name", render: (r) => <span className="inline-flex items-center gap-2 font-medium" data-testid={`proxy-group-name-${r.id}`}><Layers className="w-3.5 h-3.5 text-purple-300" />{r.name}</span> },
        { key: "proxies", label: "Proxies", sortKey: "enabled_count", render: (r) => <span className="text-[11px] text-slate-300" data-testid={`proxy-group-members-${r.id}`} title={(r.proxy_names || []).join(", ")}>
          <span className="font-mono text-slate-100">{(r.proxy_ids || []).length}</span>{(r.proxy_names || []).length ? ` · ${r.proxy_names.slice(0, 4).join(", ")}${r.proxy_names.length > 4 ? ", ..." : ""}` : " · empty"}</span> },
        { key: "enabled_count", label: "Enabled", render: (r) => <span className="font-mono text-slate-400" data-testid={`proxy-group-enabled-${r.id}`}>{r.enabled_count}/{(r.proxy_ids || []).length}</span> },
      ]}
    />
  );
}

// Proxies > Channel sources: the proxy groups, then the SOCKS5 / HTTP proxies (each one in a group or none)
export function ChannelSourceProxies({ openNew }) {
  const [lk, reloadLk] = useLookups();
  const [pxTick, setPxTick] = useState(0);
  const [grTick, setGrTick] = useState(0);
  return (
    <div className="space-y-6">
      <ProxyGroups lookups={lk} reloadKey={grTick} onChange={() => { reloadLk(); setPxTick((t) => t + 1); }} />
      <SourceProxies openNew={openNew} lookups={lk} reloadKey={pxTick} onSaved={() => setGrTick((t) => t + 1)} />
    </div>
  );
}

// SOCKS5 / HTTP proxies used to fetch channel sources (shown in the Proxies page)
export function SourceProxies({ openNew, lookups, reloadKey, onSaved }) {
  return (
    <ResourcePage testid="proxies-page" compact title="SOCKS5 / HTTP proxies" sub="Used by your servers to fetch channel sources. Pick one on each channel, movie or episode." endpoint="/admin/proxies"
      canCreate={false} openNew={openNew} createLabel="Add proxy" defaults={{ enabled: true, type: "socks5", group_id: null }} lookups={lookups} reloadKey={reloadKey} onSaved={onSaved}
      toForm={(r) => ({ ...r, ...pxParse(r.url) })}
      toBody={({ type, host, port, username, password, ...f }) => ({ ...f, url: pxUrl({ type, host, port, username, password }) })}
      fields={[
        { key: "name", label: "Name", required: true, placeholder: "SOCKS Paris" },
        { key: "type", label: "Type", type: "select", options: PX_TYPES, noEmpty: true, stringValue: true },
        { key: "host", label: "Host", required: true, placeholder: "1.2.3.4 or proxy.example.com" },
        { key: "port", label: "Port", type: "number", required: true, placeholder: "1080" },
        { key: "username", label: "Username", hint: "Leave empty if the proxy has no login" },
        { key: "password", label: "Password", type: "password" },
        { key: "group_id", label: "Proxy group", type: "select", placeholder: "No group (no backup)", optionsFrom: (l) => (l.proxy_groups || []).map((g) => ({ value: g.id, label: g.name })),
          hint: "When this proxy fails, its channels go by the other proxies of its group (Settings > Streaming > Proxy failover)." },
        { key: "enabled", label: "Enabled", type: "toggle" },
        { key: "notes", label: "Notes", type: "textarea" },
      ]}
      columns={[
        { key: "name", label: "Name", render: (r) => <span className="inline-flex items-center gap-2 font-medium"><KeyRound className="w-3.5 h-3.5 text-purple-300" />{r.name}</span> },
        { key: "group", label: "Group", sortKey: "group_name", render: (r) => (r.group_name ? <span data-testid={`src-proxy-group-${r.id}`} className="text-[11px] px-1.5 py-0.5 rounded bg-purple-500/15 text-purple-200">{r.group_name}</span>
          : <span data-testid={`src-proxy-group-${r.id}`} className="text-[11px] text-slate-500">No group</span>) },
        { key: "type", label: "Type", sortKey: "url", render: (r) => <span data-testid={`src-proxy-type-${r.id}`} className="font-mono text-[11px] px-1.5 py-0.5 rounded border border-white/10 text-slate-300">{pxParse(r.url).type.toUpperCase()}</span> },
        { key: "url", label: "Address", render: (r) => { const p = pxParse(r.url); return <span data-testid={`src-proxy-addr-${r.id}`} className="font-mono text-[11px] text-slate-400">{p.host}:{p.port}{p.username ? " · with login" : ""}</span>; } },
        { key: "enabled", label: "State", render: (r) => <Status value={r.enabled ? "enabled" : "disabled"} /> },
      ]}
    />
  );
}
