import { useEffect, useMemo, useState } from "react";
import { RefreshCw, DownloadCloud, Search } from "lucide-react";
import { api, fmt } from "../api";
import ResourcePage, { FormFields, useLookups } from "../Resource";
import { Button, Go, IconBtn, Input, Modal, Status, Tabs, cx, useToast } from "../ui";

const proxyOpts = (l) => (l.proxies || []).map((p) => ({ value: p.id, label: p.name }));
const KIND_TABS = [["live", "Live channels"], ["movie", "Movies"], ["series", "Series"]];

function provStatus(r) {
  if (!r.last_check) return ["idle", "not checked"];
  if ((r.status || "").startsWith("Error")) return ["down", "error"];
  return [String(r.status).toLowerCase() === "active" ? "online" : "connecting", r.status];
}

function ImportModal({ provider, onClose }) {
  const toast = useToast();
  const [lk] = useLookups(true);
  const [kind, setKind] = useState("live");
  const [cats, setCats] = useState([]);
  const [cat, setCat] = useState("");
  const [items, setItems] = useState([]);
  const [sel, setSel] = useState(new Set());
  const [q, setQ] = useState("");
  const [busy, setBusy] = useState("");
  const [opt, setOpt] = useState({ category_id: 0, bouquet_ids: [], server_ids: [1], always_on: true });

  useEffect(() => {
    if (!provider) return;
    setCats([]); setItems([]); setSel(new Set()); setCat("");
    setBusy("cats");
    api(`/admin/providers/${provider.id}/categories`, { query: { kind } }).then(setCats).catch((e) => toast(e.message, "err")).finally(() => setBusy(""));
  }, [provider, kind, toast]);

  const loadItems = async (c) => {
    setCat(c); setSel(new Set()); setBusy("items");
    try { setItems(await api(`/admin/providers/${provider.id}/items`, { query: { kind, category_id: c } })); } catch (e) { toast(e.message, "err"); }
    setBusy("");
  };
  const shown = useMemo(() => items.filter((i) => !q || i.name.toLowerCase().includes(q.toLowerCase())), [items, q]);
  const toggle = (id) => { const n = new Set(sel); n.has(id) ? n.delete(id) : n.add(id); setSel(n); };
  const all = () => setSel(new Set(shown.filter((i) => !i.imported).map((i) => i.id)));
  const run = async () => {
    setBusy("import");
    try {
      const r = await api(`/admin/providers/${provider.id}/import`, { method: "POST", body: { kind, ids: [...sel], ...opt } });
      toast(`${r.added} imported${r.skipped ? `, ${r.skipped} already there` : ""}`);
      loadItems(cat);
    } catch (e) { toast(e.message, "err"); }
    setBusy("");
  };
  const catOptions = [{ value: 0, label: "Same category names as the provider" }, ...(lk.categories || []).filter((c) => c.kind === kind).map((c) => ({ value: c.id, label: c.name }))];
  return (
    <Modal open={!!provider} onClose={onClose} wide title={`Import from ${provider?.name || ""}`} testid="provider-import-modal"
      footer={<><Button onClick={onClose} data-testid="import-close-btn">Close</Button>
        <Button variant="primary" icon={DownloadCloud} disabled={!sel.size} loading={busy === "import"} onClick={run} data-testid="import-run-btn">Import {sel.size || ""} selected</Button></>}>
      <div className="space-y-3">
        <Tabs testid="import-kind" value={kind} onChange={setKind} tabs={provider?.kind === "flussonic" ? KIND_TABS.slice(0, 1) : KIND_TABS} />
        <div className="grid md:grid-cols-[220px_1fr] gap-3">
          <div className="rounded-md border border-white/10 max-h-[150px] md:max-h-[360px] overflow-y-auto" data-testid="import-categories">
            {busy === "cats" && <div className="p-3 text-[11px] text-slate-500">Loading categories…</div>}
            <button type="button" onClick={() => loadItems("")} data-testid="import-cat-all" className={cx("w-full text-left px-3 py-1.5 text-xs hover:bg-white/5", cat === "" && items.length ? "bg-blue-600/15 text-blue-200" : "text-slate-300")}>All categories</button>
            {cats.map((c) => (
              <button type="button" key={c.id} onClick={() => loadItems(c.id)} data-testid={`import-cat-${c.id}`}
                className={cx("w-full text-left px-3 py-1.5 text-xs hover:bg-white/5 truncate", cat === c.id ? "bg-blue-600/15 text-blue-200" : "text-slate-300")}>{c.name}</button>
            ))}
          </div>
          <div className="space-y-2 min-w-0">
            <div className="flex gap-2">
              <div className="relative flex-1"><Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
                <Input className="pl-8" placeholder="Filter…" value={q} onChange={(e) => setQ(e.target.value)} data-testid="import-filter-input" /></div>
              <Button onClick={all} disabled={!shown.length} data-testid="import-select-all-btn">Select all</Button>
            </div>
            <div className="rounded-md border border-white/10 max-h-[300px] overflow-y-auto divide-y divide-white/5" data-testid="import-items">
              {busy === "items" && <div className="p-3 text-[11px] text-slate-500">Loading…</div>}
              {!busy && !items.length && <div className="p-3 text-[11px] text-slate-500">Pick a category in the list.</div>}
              {shown.slice(0, 1500).map((i) => (
                <label key={i.id} className={cx("flex items-center gap-2 px-3 py-1.5 text-xs", i.imported ? "opacity-50" : "cursor-pointer hover:bg-white/5")} data-testid={`import-item-${i.id}`}>
                  <input type="checkbox" disabled={i.imported} checked={sel.has(i.id)} onChange={() => toggle(i.id)} className="accent-blue-500" />
                  {i.icon ? <img src={i.icon} alt="" className="w-5 h-5 object-contain" onError={(e) => (e.target.style.display = "none")} /> : <span className="w-5" />}
                  <span className="truncate flex-1">{i.name}</span>
                  {i.alive === true && <span className="text-[10px] text-emerald-300" data-testid={`import-alive-${i.id}`}>online</span>}
                  {i.alive === false && <span className="text-[10px] text-rose-300" data-testid={`import-alive-${i.id}`}>offline</span>}
                  {i.imported && <span className="text-[10px] text-emerald-300">imported</span>}
                </label>
              ))}
            </div>
            <div className="text-[10px] font-mono text-slate-500">{shown.length} shown · {sel.size} selected</div>
          </div>
        </div>
        <FormFields value={opt} set={(k, v) => setOpt({ ...opt, [k]: v })} lookups={lk} fields={[
          { key: "category_id", label: "Put into", type: "select", options: catOptions, placeholder: undefined },
          { key: "bouquet_ids", label: "Add to bouquets", type: "multiselect", optionsFrom: (l) => (l.bouquets || []).map((b) => ({ value: b.id, label: b.name })) },
          ...(kind === "live" ? [
            { key: "server_ids", label: "Delivered by", type: "multiselect", optionsFrom: (l) => (l.servers || []).map((s) => ({ value: s.id, label: s.name })) },
            { key: "always_on", label: "Mode", type: "toggle", toggleLabel: "Always live (off = on demand)" },
          ] : []),
        ]} />
      </div>
    </Modal>
  );
}

export default function Providers() {
  const [imp, setImp] = useState(null);
  const check = async (r, ctx) => {
    try { const p = await api(`/admin/providers/${r.id}/check`, { method: "POST" }); ctx.toast(`${r.name}: ${p.status} · ${p.active_cons ?? 0}/${p.max_connections ?? "?"} connections`); ctx.reload(); }
    catch (e) { ctx.toast(e.message, "err"); ctx.reload(); }
  };
  return (
    <>
      <ResourcePage testid="providers-page" title="Providers" sub="Xtream accounts of your source providers and Flussonic servers: check them, browse and import channels, movies and series"
        endpoint="/admin/providers" createLabel="Add provider" defaults={{ kind: "xtream", output: "ts", enabled: true }}
        fields={[
          { key: "name", label: "Name", required: true },
          { key: "kind", label: "Type", type: "select", stringValue: true, placeholder: undefined, options: [{ value: "xtream", label: "Xtream provider" }, { value: "flussonic", label: "Flussonic Media Server" }],
            hint: "Flussonic: its streams are listed with its API (an API user of the Flussonic server) and imported as channels playing them directly, in HLS or MPEG-TS; online / offline shown in Import, renamed streams follow" },
          { key: "url", label: "Server URL", required: true, placeholder: "http://provider.example:8080 · Flussonic: http://flussonic.example:80" },
          { key: "username", label: "Username", required: true },
          { key: "password", label: "Password", type: "password", required: true, show: (v) => !v.id },
          { key: "password", label: "New password", type: "password", placeholder: "Leave empty to keep the current one", show: (v) => !!v.id },
          { key: "output", label: "Live format", type: "select", stringValue: true, placeholder: undefined, options: [{ value: "ts", label: "MPEG-TS (.ts)" }, { value: "m3u8", label: "HLS (.m3u8)" }] },
          { key: "proxy_id", label: "Source proxy", type: "select", optionsFrom: proxyOpts, placeholder: "Direct (no proxy)" },
          { key: "user_agent", label: "User agent", placeholder: "Default from settings" },
          { key: "enabled", label: "Enabled", type: "toggle", toggleLabel: "Check the account every 10 minutes" },
          { key: "notes", label: "Notes", type: "textarea", full: true },
        ]}
        columns={[
          { key: "name", label: "Name", render: (r) => <span className="font-medium">{r.name}</span> },
          { key: "url", label: "Server", className: "max-w-[220px] truncate", render: (r) => <span className="font-mono text-[11px] text-slate-400">{r.kind === "flussonic" && <span className="mr-1.5 px-1 py-0.5 rounded bg-cyan-500/15 text-cyan-300 text-[10px]" data-testid={`prov-flussonic-${r.id}`}>Flussonic</span>}{r.url}</span> },
          { key: "status", label: "Account", render: (r) => { const [v, l] = provStatus(r); return <span title={r.status}><Status value={v} label={l} testid={`provider-status-${r.id}`} /></span>; } },
          { key: "cons", label: "Connections", sortKey: "active_cons", render: (r) => <span className="font-mono" data-testid={`provider-cons-${r.id}`}>{r.active_cons ?? "—"}<span className="text-slate-600">/{r.max_connections ?? "—"}</span></span> },
          { key: "expires_at", label: "Expires", render: (r) => <span className="font-mono text-slate-400">{r.expires_at ? fmt.date(r.expires_at) : "—"}</span> },
          { key: "imported", label: "Imported", sortKey: "live_count", render: (r) => <span className="font-mono text-[11px]">
            <Go to={`/streams?provider_id=${r.id}`} testid={`provider-live-${r.id}`} className="text-blue-300">{r.live_count} live</Go> · <Go to={`/movies?provider_id=${r.id}`} testid={`provider-movies-${r.id}`} className="text-blue-300">{r.movie_count} movies</Go> · <span className="text-slate-400">{r.series_count} series</span></span> },
        ]}
        rowActions={(r, ctx) => <>
          <IconBtn icon={RefreshCw} title="Check account" data-testid={`provider-check-${r.id}`} onClick={() => check(r, ctx)} />
          <IconBtn icon={DownloadCloud} title="Browse & import" data-testid={`provider-import-${r.id}`} onClick={() => setImp(r)} />
        </>}
      />
      <ImportModal provider={imp} onClose={() => setImp(null)} />
    </>
  );
}
