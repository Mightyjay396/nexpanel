import { useCallback, useEffect, useState } from "react";
import { useSearchParams } from "react-router-dom";
import { Plus, Send, Lock, Trash2, Check, RefreshCw, Pencil, Undo2 } from "lucide-react";
import { api, fmt } from "../api";
import { DataTable, FormFields, nextSort, useLookups } from "../Resource";
import { FilterControl, Pager, useBranchOwners } from "../Filters";
import { useAuth } from "../App";
import { Button, Card, Confirm, Field, IconBtn, Input, Modal, PageHead, Select, Status, Tabs, Textarea, cx, useToast } from "../ui";
import { useUrlAction, useUrlTab } from "../urlAction";
import { LineNotes, NoteBtn, OnlineDot, adminLineBody, adminLineFields } from "./Business";
import { resellerLineBody, resellerLineFields, usePackages } from "./Reseller";

const useList = (path, query) => {
  const toast = useToast();
  const [rows, setRows] = useState([]);
  const [loading, setLoading] = useState(true);
  const q = JSON.stringify(query || {});
  const load = useCallback(() => {
    setLoading(true);
    api(path, { query: JSON.parse(q) }).then(setRows).catch((e) => toast(e.message, "err")).finally(() => setLoading(false));
  }, [path, q, toast]);
  useEffect(() => { load(); }, [load]);
  return [rows, load, loading];
};

const when = (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.updated_at || r.created_at)}</span>;
const STATUS_TABS = [["open", "Open"], ["closed", "Closed"], ["all", "All"]];

/* ---------------- Tickets (admin + reseller) ---------------- */
export function Tickets({ admin }) {
  const base = admin ? "/admin/tickets" : "/reseller/tickets";
  const [status, setStatus] = useState("open");
  const [q, setQ] = useState("");
  const [rows, load, loading] = useList(base, { status, q });
  const [sp, setSp] = useSearchParams();
  const [open, setOpen] = useState(null);
  const [creating, setCreating] = useState(false);
  // opened from the top bar bell: /tickets?id=12
  useEffect(() => { const id = Number(sp.get("id")); if (id) { setOpen(id); setSp({}, { replace: true }); } }, [sp, setSp]);
  const cols = [
    { key: "id", label: "#", render: (r) => <span className="font-mono text-slate-400">{r.id}</span> },
    { key: "subject", label: "Subject", render: (r) => <span className={cx(r.unread && "font-semibold text-white")} data-testid={`ticket-subject-${r.id}`}>{r.unread && <span className="inline-block w-1.5 h-1.5 rounded-full bg-blue-400 mr-2 align-middle" />}{r.subject}</span> },
    ...(admin ? [{ key: "reseller", label: "Reseller", render: (r) => <span className="font-mono text-blue-300">{r.reseller}</span> }] : []),
    { key: "last_message", label: "Last message", className: "max-w-[360px] truncate", render: (r) => <span className="text-slate-400">{r.last_message}</span> },
    { key: "status", label: "Status", render: (r) => <Status value={r.status === "closed" ? "disabled" : r.status === "answered" ? "active" : "trial"} label={r.status} testid={`ticket-status-${r.id}`} /> },
    { key: "updated_at", label: "Updated", render: when },
  ];
  return (
    <div className="space-y-4 rise" data-testid="tickets-page">
      <PageHead title="Tickets" sub={admin ? "Questions and requests from your resellers" : "Ask the administrators for help"}>
        {!admin && <Button variant="primary" icon={Plus} onClick={() => setCreating(true)} data-testid="ticket-new-btn">New ticket</Button>}
      </PageHead>
      <Card>
        <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
          <Tabs testid="tickets-status-tab" value={status} onChange={setStatus} tabs={STATUS_TABS} />
          <Input className="ml-auto w-56" placeholder="Search" value={q} onChange={(e) => setQ(e.target.value)} data-testid="tickets-search-input" />
        </div>
        <DataTable testid="tickets-table" rows={rows} columns={cols} loading={loading} onRowClick={(r) => setOpen(r.id)} />
      </Card>
      {creating && <NewTicket onClose={() => setCreating(false)} onDone={(id) => { setCreating(false); load(); setOpen(id); }} />}
      {open && <TicketView id={open} base={base} admin={admin} onClose={() => { setOpen(null); load(); }} />}
    </div>
  );
}

function NewTicket({ onClose, onDone }) {
  const toast = useToast();
  const [v, setV] = useState({ subject: "", body: "" });
  const [busy, setBusy] = useState(false);
  const send = async () => {
    setBusy(true);
    try { const r = await api("/reseller/tickets", { method: "POST", body: v }); toast("Ticket sent"); onDone(typeof r === "number" ? r : r.id); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Modal open onClose={onClose} title="New ticket" testid="ticket-new-modal"
      footer={<><Button onClick={onClose} data-testid="ticket-new-cancel">Cancel</Button><Button variant="primary" icon={Send} loading={busy} onClick={send} data-testid="ticket-new-submit">Send</Button></>}>
      <div className="space-y-3">
        <Field label="Subject"><Input value={v.subject} maxLength={150} onChange={(e) => setV({ ...v, subject: e.target.value })} data-testid="ticket-new-subject" /></Field>
        <Field label="Message"><Textarea rows={6} value={v.body} onChange={(e) => setV({ ...v, body: e.target.value })} data-testid="ticket-new-body" /></Field>
      </div>
    </Modal>
  );
}

function TicketView({ id, base, admin, onClose }) {
  const toast = useToast();
  const [d, setD] = useState(null);
  const [body, setBody] = useState("");
  const [busy, setBusy] = useState(false);
  const load = useCallback(() => api(`${base}/${id}`).then((x) => { setD(x); window.dispatchEvent(new Event("np:tickets")); }).catch((e) => toast(e.message, "err")), [base, id, toast]);
  useEffect(() => { load(); }, [load]);
  const act = async (path, b) => {
    setBusy(true);
    try { await api(`${base}/${id}/${path}`, { method: "POST", body: b }); setBody(""); await load(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const t = d?.ticket;
  return (
    <Modal open wide onClose={onClose} title={t ? `#${t.id} · ${t.subject}` : "Ticket"} testid="ticket-view-modal"
      footer={t && t.status !== "closed" ? (
        <><Button icon={Lock} onClick={() => act("close")} disabled={busy} data-testid="ticket-close-btn">Close ticket</Button>
          <Button variant="primary" icon={Send} loading={busy} disabled={!body.trim()} onClick={() => act("reply", { body })} data-testid="ticket-reply-btn">Reply</Button></>
      ) : <Button onClick={onClose} data-testid="ticket-view-done">Close</Button>}>
      <div className="space-y-3 max-h-[55vh] overflow-y-auto pr-1" data-testid="ticket-messages">
        {(d?.messages || []).map((m) => (
          <div key={m.id} data-testid={`ticket-message-${m.id}`} className={cx("rounded-lg p-3 border text-sm", m.from_admin ? "border-blue-500/30 bg-blue-500/5 ml-8" : "border-white/10 bg-white/[0.02] mr-8")}>
            <div className="flex justify-between text-[11px] text-slate-400 mb-1 font-mono"><span>{m.from_admin ? (admin ? m.author_name : "Support") : m.author_name}</span><span>{fmt.dateTime(m.created_at)}</span></div>
            <div className="whitespace-pre-wrap text-slate-200">{m.body}</div>
          </div>
        ))}
      </div>
      {t && t.status !== "closed" && <Textarea className="mt-3" rows={4} placeholder="Write a reply" value={body} onChange={(e) => setBody(e.target.value)} data-testid="ticket-reply-input" />}
      {t?.status === "closed" && <p className="mt-3 text-xs text-slate-500" data-testid="ticket-closed-note">This ticket is closed.{!admin && " Open a new one if you need more help."}</p>}
    </Modal>
  );
}

/* ---------------- Advanced blocks (admin) ---------------- */
const BLOCK_KINDS = [["ip", "IP address / range"], ["country", "Country"], ["asn", "Network (ASN)"], ["ua", "App / user agent"]];
const BLOCK_HINT = { ip: "One IP or CIDR per line, e.g. 203.0.113.7 or 198.51.100.0/24", country: "Two-letter country codes, one per line, e.g. RU", asn: "AS numbers, one per line, e.g. 16509 or AS16509", ua: "Text found in the user agent, one per line (not case-sensitive)" };

export function Blocks() {
  const toast = useToast();
  const [kind, setKind] = useUrlTab("kind", BLOCK_KINDS.map(([k]) => k), "ip");
  const [rows, load, loading] = useList("/admin/blocks");
  const [v, setV] = useState({ values: "", note: "" });
  const [del, setDel] = useState(null);
  const [busy, setBusy] = useState(false);
  const add = async () => {
    setBusy(true);
    try { const r = await api("/admin/blocks", { method: "POST", body: { kind, ...v } }); toast(`${r} rule(s) added`); setV({ values: "", note: "" }); load(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const remove = async () => {
    try { await api(`/admin/blocks/${del.id}`, { method: "DELETE" }); toast("Rule removed"); load(); } catch (e) { toast(e.message, "err"); }
    setDel(null);
  };
  const shown = rows.filter((r) => r.kind === kind);
  const cols = [
    { key: "value", label: "Blocked", render: (r) => <span className="font-mono text-slate-100" data-testid={`block-value-${r.id}`}>{r.value}</span> },
    { key: "note", label: "Note", render: (r) => <span className="text-slate-400">{r.note || "—"}</span> },
    { key: "created_at", label: "Added", render: when },
  ];
  return (
    <div className="space-y-4 rise" data-testid="blocks-page">
      <PageHead title="Blocks" sub="Refuse streams, playlists and boxes by IP, country, network or app — applied on every streaming server within seconds" />
      <Card className="p-2"><Tabs testid="blocks-kind-tab" value={kind} onChange={setKind} tabs={BLOCK_KINDS.map(([k, l]) => [k, `${l} (${rows.filter((r) => r.kind === k).length})`])} /></Card>
      <div className="grid lg:grid-cols-[360px_1fr] gap-4">
        <Card className="p-5 space-y-3 self-start" data-testid="blocks-add-card">
          <Field label="Add" hint={BLOCK_HINT[kind]}><Textarea rows={5} value={v.values} onChange={(e) => setV({ ...v, values: e.target.value })} data-testid="blocks-values-input" /></Field>
          <Field label="Note (optional)"><Input value={v.note} onChange={(e) => setV({ ...v, note: e.target.value })} data-testid="blocks-note-input" /></Field>
          <Button variant="primary" icon={Plus} loading={busy} disabled={!v.values.trim()} onClick={add} data-testid="blocks-add-btn">Block</Button>
        </Card>
        <Card><DataTable testid="blocks-table" rows={shown} columns={cols} loading={loading}
          rowActions={(r) => <IconBtn icon={Trash2} tone="danger" title="Remove" onClick={() => setDel(r)} data-testid={`block-delete-${r.id}`} />} /></Card>
      </div>
      <Confirm open={!!del} title="Remove this block?" message={del?.value} onCancel={() => setDel(null)} onConfirm={remove} />
    </div>
  );
}

/* ---------------- Anti-resale alerts (admin) ---------------- */
export function ResaleAlerts() {
  const toast = useToast();
  const [status, setStatus] = useState("open");
  const [rows, load, loading] = useList("/admin/alerts", { status });
  const done = async (r) => {
    try { await api(`/admin/alerts/${r.id}/handled`, { method: "POST" }); toast("Marked as handled"); load(); } catch (e) { toast(e.message, "err"); }
  };
  const cols = [
    { key: "created_at", label: "Time", render: when },
    { key: "username", label: "Line", render: (r) => <span className="font-mono text-blue-300" data-testid={`alert-line-${r.id}`}>{r.username}</span> },
    { key: "owner_name", label: "Reseller", render: (r) => <span className="font-mono">{r.owner_name || "—"}</span> },
    { key: "reason", label: "Why", render: (r) => <span className="text-amber-200" data-testid={`alert-reason-${r.id}`}>{r.reason}</span> },
    { key: "ips", label: "IPs / countries", className: "max-w-[320px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-400" title={(r.ips || []).join(", ")}>{(r.ips || []).length} IPs · {(r.countries || []).join(", ") || "—"}</span> },
    { key: "line_enabled", label: "Line status", render: (r) => <Status value={r.line_enabled === false ? "disabled" : r.line_enabled == null ? "expired" : "active"} label={r.line_enabled == null ? "deleted" : undefined} /> },
  ];
  return (
    <div className="space-y-4 rise" data-testid="alerts-page">
      <PageHead title="Resale alerts" sub="Lines used from too many places at once. Alerts only — nothing is blocked automatically.">
        <IconBtn icon={RefreshCw} title="Refresh" onClick={load} data-testid="alerts-refresh-btn" />
      </PageHead>
      <Card>
        <div className="p-3 border-b border-white/10"><Tabs testid="alerts-status-tab" value={status} onChange={setStatus} tabs={[["open", "To review"], ["handled", "Handled"], ["all", "All"]]} /></div>
        <DataTable testid="alerts-table" rows={rows} columns={cols} loading={loading}
          rowActions={(r) => !r.handled && <IconBtn icon={Check} title="Mark as handled" onClick={() => done(r)} data-testid={`alert-handled-${r.id}`} />} />
      </Card>
    </div>
  );
}

/* ---------------- MAG / Enigma2 boxes (admin + reseller) ---------------- */
export function Devices({ admin }) {
  const base = admin ? "/admin/devices" : "/reseller/devices";
  const toast = useToast();
  const [kind, setKind] = useUrlTab("kind", ["mag", "enigma2"], "mag");
  const add = useUrlAction("new");
  const [q, setQ] = useState("");
  const [fv, setFv] = useState({});
  const [page, setPage] = useState(1);
  const [per, setPer] = useState(50);
  const [sort, setSort] = useState(null);
  const [data, setData] = useState({ rows: [], total: 0 });
  const [loading, setLoading] = useState(true);
  const { user } = useAuth();
  const [lk] = useLookups(!!admin);
  const branch = useBranchOwners(admin ? null : user);
  const load = useCallback(() => {
    setLoading(true);
    api(base, { query: { kind, q, page, per_page: per, ...(sort ? { sort: sort.key, dir: sort.dir } : {}), ...Object.fromEntries(Object.entries(fv).filter(([, v]) => v)) } })
      .then(setData).catch((e) => toast(e.message, "err")).finally(() => setLoading(false));
  }, [base, kind, q, fv, page, per, toast, sort]);
  useEffect(() => { const t = setTimeout(load, 200); return () => clearTimeout(t); }, [load]);
  const rows = data.rows || [];
  // XUI MAG / Enigma2 filters: reseller and status of the line
  const filters = [
    ...(admin || branch.length > 1 ? [{ key: "owner_id", label: "All resellers", options: () => (admin ? [{ value: "none", label: "Admin" }, ...(lk.resellers || []).map((r) => ({ value: r.id, label: r.name }))] : branch) }] : []),
    { key: "status", label: "Any status", options: [["active", "Active"], ["disabled", "Disabled"], ["expired", "Expired"], ["trial", "Trial"], ["expiring", "Expiring soon"]].map(([value, label]) => ({ value, label })) },
  ];
  const [edit, setEdit] = useState(null);
  useEffect(() => { if (add) setEdit({ kind }); }, [add]); // eslint-disable-line react-hooks/exhaustive-deps
  const [del, setDel] = useState(null);
  const remove = async () => {
    try { await api(`${base}/${del.id}`, { method: "DELETE" }); toast("Box removed"); load(); } catch (e) { toast(e.message, "err"); }
    setDel(null);
  };
  const cols = [
    { key: "mac", label: "MAC address", render: (r) => (
      <div className="min-w-0">
        <span className="inline-flex items-center gap-1.5"><OnlineDot r={{ ...r, id: r.line_id }} /><span className="font-mono text-slate-100" data-testid={`device-mac-${r.id}`}>{r.mac}</span></span>
        <LineNotes r={{ ...r, id: r.line_id }} />
      </div>) },
    { key: "username", label: "Line", render: (r) => <span className="font-mono text-blue-300">{r.username}</span> },
    ...(admin ? [{ key: "owner_name", label: "Reseller", render: (r) => <span className="font-mono">{r.owner_name || "—"}</span> }] : []),
    ...(kind === "mag" ? [{ key: "stb_type", label: "Model", render: (r) => <span className="text-slate-400">{r.stb_type || "—"}</span> }] : []),
    { key: "expires_at", label: "Expires", render: (r) => <span className="font-mono text-slate-400" data-testid={`device-expires-${r.id}`}>{r.expires_at ? fmt.expiry(r.expires_at) : "Never"}</span> },
    { key: "last_seen", label: "Last seen", render: (r) => <span className="font-mono text-slate-400">{fmt.dateTime(r.last_seen)}</span> },
    { key: "enabled", label: "Status", render: (r) => <Status value={r.enabled ? (r.expires_at && new Date(r.expires_at) < new Date() ? "expired" : "active") : "disabled"} testid={`device-status-${r.id}`} /> },
  ];
  return (
    <div className="space-y-4 rise" data-testid="devices-page">
      <PageHead title="MAG & Enigma2" sub="Boxes are linked to a line by their MAC address, like in XUI">
        <Button variant="primary" icon={Plus} onClick={() => setEdit({ kind })} data-testid="device-add-btn">Add a box</Button>
      </PageHead>
      <Card>
        <div className="flex flex-wrap items-center gap-2 p-3 border-b border-white/10">
          <Tabs testid="devices-kind-tab" value={kind} onChange={(k) => { setKind(k); setPage(1); }} tabs={[["mag", "MAG"], ["enigma2", "Enigma2"]]} />
          <Input className="w-56" placeholder="MAC, line, model, IP…" value={q} onChange={(e) => { setQ(e.target.value); setPage(1); }} data-testid="devices-search-input" />
          {filters.map((f) => <FilterControl key={f.key} f={f} fv={fv} set={(x) => { setFv({ ...fv, ...x }); setPage(1); }} />)}
        </div>
        <DataTable testid="devices-table" rows={rows} columns={cols} loading={loading} sort={sort} onSort={(k) => { setSort(nextSort(k)); setPage(1); }}
          rowActions={(r) => <><NoteBtn line={{ ...r, id: r.line_id }} base={admin ? "/admin" : "/reseller"} admin={!!admin} onDone={load} /><IconBtn icon={Pencil} title="Edit" onClick={() => setEdit(r)} data-testid={`device-edit-${r.id}`} /><IconBtn icon={Trash2} tone="danger" title="Remove" onClick={() => setDel(r)} data-testid={`device-delete-${r.id}`} /></>} />
        <Pager total={data.total || 0} page={page} per={per} setPage={setPage} setPer={setPer} testid="devices" />
      </Card>
      {edit && <DeviceForm base={base} admin={admin} lookups={lk} value={edit} onClose={() => setEdit(null)} onDone={() => { setEdit(null); load(); }} />}
      <Confirm open={!!del} title="Remove this box?" message={`${del?.mac} — the line itself is kept.`} onCancel={() => setDel(null)} onConfirm={remove} />
    </div>
  );
}

// like XUI: editing a box edits its line too (package, expiry, bouquets, restrictions, notes...), with the fields of Lines
function useBoxLine(admin, lineId) {
  const toast = useToast();
  const [line, setLine] = useState(null);
  useEffect(() => {
    if (lineId) api(`${admin ? "/admin" : "/reseller"}/lines/${lineId}`).then(setLine).catch((e) => { setLine(false); toast(e.message, "err"); });
  }, [admin, lineId, toast]);
  return [line, setLine];
}

function BoxLineFields({ fields, line, setLine, lookups }) {
  if (line === false) return null;
  if (!line) return <p className="text-xs text-slate-500" data-testid="device-line-loading">Loading the line…</p>;
  // PackagePick reads every change from the latest value: apply them one after another
  const set = (k, x) => setLine((l) => ({ ...l, [k]: x }));
  return (
    <div className="space-y-3 border-t border-white/10 pt-4" data-testid="device-line-fields">
      <div className="text-xs uppercase tracking-wider text-slate-400">Line <span className="font-mono normal-case text-blue-300" data-testid="device-line-username">{line.username}</span></div>
      <FormFields fields={fields} value={line} set={set} lookups={lookups} />
    </div>
  );
}

function DeviceForm({ base, admin, lookups, value, onClose, onDone }) {
  const toast = useToast();
  const { user } = useAuth();
  const isNew = !value.id;
  const [v, setV] = useState({ mode: "package", ...value });
  const [pk, setPk] = useState([]);
  const [busy, setBusy] = useState(false);
  const [line, setLine] = useBoxLine(admin, isNew ? null : value.line_id);
  const rpk = usePackages(!admin && !isNew);
  const lineFields = admin ? adminLineFields : resellerLineFields(user, rpk);
  useEffect(() => { if (isNew) api(admin ? "/admin/packages" : "/reseller/packages").then((r) => setPk(r.rows || r.items || r)).catch(() => {}); }, [isNew, admin]);
  const set = (k, x) => setV({ ...v, [k]: x });
  const save = async () => {
    setBusy(true);
    const body = isNew ? { kind: v.kind, mac: v.mac, lock_device: !!v.lock_device, ...(v.mode === "line" ? { line_id: Number(v.line_id) } : { package_id: Number(v.package_id) }) } : { mac: v.mac, lock_device: !!v.lock_device, reset: !!v.reset };
    try {
      await api(isNew ? base : `${base}/${v.id}`, { method: isNew ? "POST" : "PUT", body });
      if (!isNew && line) await api(`${admin ? "/admin" : "/reseller"}/lines/${line.id}`, { method: "PUT", body: (admin ? adminLineBody : resellerLineBody(user, lineFields))(line) });
      toast(isNew ? "Box added" : "Box saved");
      onDone();
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <Modal open onClose={onClose} wide={!isNew} title={isNew ? `Add ${v.kind === "mag" ? "a MAG" : "an Enigma2"} box` : `Edit ${v.kind === "enigma2" ? "Enigma2" : "MAG"} box`} testid="device-form-modal"
      footer={<><Button onClick={onClose} data-testid="device-form-cancel">Cancel</Button><Button variant="primary" loading={busy} onClick={save} data-testid="device-form-save">Save</Button></>}>
      <div className="space-y-3">
        <Field label="MAC address" hint="e.g. 00:1A:79:12:34:56"><Input value={v.mac || ""} onChange={(e) => set("mac", e.target.value)} data-testid="device-form-mac" /></Field>
        {isNew && <>
          <Field label="Line">
            <Select value={v.mode} onChange={(e) => set("mode", e.target.value)} data-testid="device-form-mode"
              options={[{ value: "package", label: "Create a new line from a package" }, { value: "line", label: "Use an existing line (ID)" }]} />
          </Field>
          {v.mode === "package"
            ? <Field label="Package"><Select value={v.package_id || ""} placeholder="Choose a package" onChange={(e) => set("package_id", e.target.value)} data-testid="device-form-package"
                options={(Array.isArray(pk) ? pk : []).map((p) => ({ value: p.id, label: p.credit_cost != null && !admin ? `${p.name} · ${p.credit_cost} credits` : p.name }))} /></Field>
            : <Field label="Line ID"><Input type="number" value={v.line_id || ""} onChange={(e) => set("line_id", e.target.value)} data-testid="device-form-line-id" /></Field>}
        </>}
        {(v.kind === "mag") && <label className="flex items-center gap-2 text-sm"><input type="checkbox" className="accent-blue-500" checked={!!v.lock_device} onChange={(e) => set("lock_device", e.target.checked)} data-testid="device-form-lock" />Lock to this box (serial number and device ID)</label>}
        {!isNew && v.bound && <label className="flex items-center gap-2 text-sm"><input type="checkbox" className="accent-blue-500" checked={!!v.reset} onChange={(e) => set("reset", e.target.checked)} data-testid="device-form-reset" />Forget the box identity (to replace a broken box)</label>}
        {!isNew && <BoxLineFields fields={lineFields} line={line} setLine={setLine} lookups={lookups} />}
      </div>
    </Modal>
  );
}

/* ---------------- Refund & delete a line (admin + reseller) ---------------- */
export function RefundBtn({ line, base, onDone }) {
  const toast = useToast();
  const [q, setQ] = useState(null);
  const [busy, setBusy] = useState(false);
  const ask = async () => {
    try { setQ(await api(`${base}/lines/${line.id}/refund`)); } catch (e) { toast(e.message, "err"); }
  };
  const go = async () => {
    setBusy(true);
    try { const r = await api(`${base}/lines/${line.id}/refund`, { method: "POST" }); toast(`Line deleted · ${fmt.credits(r.refund)} credits refunded`); setQ(null); onDone?.(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <>
      <IconBtn icon={Undo2} title="Refund & delete" tone="danger" data-testid={`refund-line-${line.id}`} onClick={ask} />
      <Confirm open={!!q} busy={busy} title={`Refund & delete ${line.username}?`} onCancel={() => setQ(null)} onConfirm={go}
        message={q && <span data-testid="refund-quote">{fmt.credits(q.paid)} credits paid, {q.used} month(s) started → <b className="text-emerald-300">{fmt.credits(q.refund)} credits</b> go back to the reseller. The line is deleted. Refunds are possible within {q.days} days of the purchase.</span>} />
    </>
  );
}
