import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AlertTriangle, Check, Info, ListChecks, Plus, RotateCcw, Search, Trash2, X } from "lucide-react";
import { api } from "../api";
import { DatePick } from "../DatePick";
import { useAuth } from "../App";
import { can } from "../perms";
import { DataTable, nextSort, useLookups } from "../Resource";
import { LookupSelect, Pager } from "../Filters";
import { Button, Card, Confirm, Input, PageHead, Select, Tabs, Textarea, Toggle, cx, useToast } from "../ui";
import { FORMATS } from "./Business";
import { AUDIO_MODES, KINDS, RENEW_SETS, SUB_MODES, ago, buildBody, fieldOf, keyLabel, missing, newChange, renewing, sentence, show } from "./massFields";
import { AUDIO_FORMATS } from "./Tracks";
import { AutoRestartField } from "./AutoRestart";
import { CountrySelect } from "../countries";
import { useUrlTab } from "../urlAction";

// big pages to tick thousands of items at once (XC VM style)
const MASS_SIZES = [50, 100, 250, 500, 1000, 3000, 5000];
const withLive = (kind, f) => (kind === "streams" && !f.stream_type ? { ...f, stream_type: "live" } : f);

function StepHead({ n, title, sub, done }) {
  return (
    <div className="flex items-start gap-3">
      <span className={cx("w-6 h-6 shrink-0 rounded-full grid place-items-center text-[11px] font-bold font-mono transition-colors", done ? "bg-emerald-500/20 text-emerald-300" : "bg-blue-600/25 text-blue-200")}>
        {done ? <Check className="w-3.5 h-3.5" /> : n}
      </span>
      <div className="min-w-0"><h2 className="font-mono text-sm font-semibold text-slate-100">{title}</h2>{sub && <p className="text-[11px] text-slate-500 mt-0.5">{sub}</p>}</div>
    </div>
  );
}

function Segmented({ value, options, onChange, testid }) {
  return (
    <div className="inline-flex flex-wrap rounded-md border border-white/10 bg-side p-0.5" data-testid={testid}>
      {options.map(([v, l]) => (
        <button type="button" key={String(v)} onClick={() => onChange(v)} data-testid={`${testid}-${v}`}
          className={cx("px-2.5 h-7 rounded text-[11px] font-medium transition-colors", value === v ? "bg-blue-600/30 text-blue-100" : "text-slate-400 hover:text-slate-200")}>{l}</button>
      ))}
    </div>
  );
}

function Chips({ options, value, onChange, testid }) {
  if (!options.length) return <p className="text-[11px] text-slate-500">Nothing to choose yet</p>;
  return (
    <div className="flex flex-wrap gap-1.5" data-testid={testid}>
      {options.map((o) => { const on = value.includes(o.value); return (
        <button type="button" key={o.value} data-testid={`${testid}-opt-${o.value}`} onClick={() => onChange(on ? value.filter((x) => x !== o.value) : [...value, o.value])}
          className={cx("px-2 py-0.5 rounded text-[11px] border transition-colors", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400 hover:text-slate-200")}>{o.label}</button>); })}
    </div>
  );
}

const MODES = {
  int: [["set", "Set to"], ["add", "Increase by"], ["sub", "Decrease by"]],
  notes: [["set", "Replace with"], ["append", "Add a line"]],
  list: [["add", "Add to"], ["remove", "Remove from"], ["replace", "Only these"]],
  expiry: [["extend", "Add days"], ["renew", "Renew with a package"], ["date", "Set a date"], ["never", "Never expires"]],
  tmdb: [["fill", "Fill the empty info"], ["replace", "Replace with TMDB"]],
  audio: AUDIO_MODES,
  subs: SUB_MODES,
  overlay: [["copy", "Copy from a channel"], ["off", "Turn off"]],
};
const MODED = ["expiry", "list", "tmdb", "audio", "subs", "overlay"];

function AudioRule({ c, set, tid }) {
  if (c.mode !== "rule") return null;
  const put = (p) => set({ value: { ...c.value, ...p } });
  return (
    <div className="grid sm:grid-cols-2 gap-2" data-testid={`${tid}-rule`}>
      <Input value={c.value.langs} onChange={(e) => put({ langs: e.target.value })} placeholder="Languages: fra, eng (empty = any)" data-testid={`${tid}-langs`} />
      <Select value={c.value.fmt} onChange={(e) => put({ fmt: e.target.value })} options={AUDIO_FORMATS.map(([value, label]) => ({ value, label }))} data-testid={`${tid}-format`} />
      <Toggle checked={c.value.ad} onChange={(ad) => put({ ad })} label="Also send the described tracks (AD)" testid={`${tid}-ad`} />
    </div>
  );
}

function TreeEditor({ c, set, lookups, tid }) {
  const srv = (lookups.servers || []).map((x) => ({ value: x.id, label: x.name }));
  const put = (p) => set({ value: { ...c.value, ...p } });
  return (
    <div className="flex flex-wrap items-center gap-2 text-[11px] text-slate-400" data-testid={tid}>
      <div className="w-48"><Select value={c.value.server || ""} placeholder="Server…" options={srv} onChange={(e) => put({ server: e.target.value ? Number(e.target.value) : undefined })} data-testid={`${tid}-server`} /></div>
      <span>takes the channel from</span>
      <div className="w-48"><Select value={c.value.parent} options={[{ value: 0, label: "The source" }, ...srv.filter((x) => x.value !== c.value.server)]} onChange={(e) => put({ parent: Number(e.target.value) })} data-testid={`${tid}-parent`} /></div>
    </div>
  );
}

function ExpiryEditor({ c, set, lookups, tid }) {
  const pk = (lookups.packages || []).filter((p) => !p.is_trial && p.enabled !== false);
  if (c.mode === "extend") return <div className="flex items-center gap-2"><Input type="number" min="1" className="w-28" value={c.value} onChange={(e) => set({ value: e.target.value })} data-testid={`${tid}-days`} /><span className="text-[11px] text-slate-400">days, from today for expired lines</span></div>;
  if (c.mode === "date") return <div className="max-w-xs"><DatePick testid={`${tid}-date`} value={c.value || null} onChange={(x) => set({ value: x })} quick /></div>;
  if (c.mode === "never") return <p className="text-[11px] text-slate-400">The lines never expire.</p>;
  return (
    <div className="space-y-1.5">
      <Select data-testid={`${tid}-package`} value={c.value || ""} placeholder="Choose a package…" onChange={(e) => set({ value: e.target.value ? Number(e.target.value) : null })}
        options={pk.map((p) => ({ value: p.id, label: `${p.name} — ${p.duration_days} days · ${p.max_connections} conn.` }))} />
      <p className="text-[11px] text-slate-500">Sets the package, connections and formats; each line keeps its bouquets that are in the new package (none of them: the package's). Days left are kept only for lines that keep the same number of connections; the others start today.</p>
    </div>
  );
}

function ChangeEditor({ kind, c, set, lookups }) {
  const f = fieldOf(kind, c.key);
  const tid = `mass-value-${c.key}`;
  const modes = MODED.includes(f.type) || (f.rel && MODES[f.type]) ? MODES[f.type] : null;
  return (
    <div className="space-y-2">
      {modes && <Segmented value={c.mode} options={modes} onChange={(mode) => set({ mode, ...(f.type === "expiry" ? { value: { extend: 30, date: null, never: null, renew: null }[mode] } : {}) })} testid={`${tid}-mode`} />}
      {f.type === "bool" && <Segmented value={c.value} options={[[true, f.on || "Yes"], [false, f.off || "No"]]} onChange={(value) => set({ value })} testid={tid} />}
      {f.type === "int" && <Input type="number" min={f.min ?? 0} className="w-32" value={c.value} onChange={(e) => set({ value: e.target.value })} data-testid={tid} />}
      {f.type === "text" && <Input value={c.value} onChange={(e) => set({ value: e.target.value })} placeholder="Empty = clear" data-testid={tid} />}
      {f.type === "country" && <div className="w-72"><CountrySelect value={c.value} onChange={(value) => set({ value })} testid={tid} /></div>}
      {f.type === "notes" && <Textarea rows={2} value={c.value} onChange={(e) => set({ value: e.target.value })} placeholder={c.mode === "append" ? "Line added at the end" : "Empty = clear"} data-testid={tid} />}
      {f.type === "select" && <Select data-testid={tid} value={c.value === undefined ? "" : c.value === null ? "__none" : c.value} placeholder="Choose…"
        options={[...(f.none ? [{ value: "__none", label: f.none }] : []), ...f.options(lookups)]}
        onChange={(e) => set({ value: e.target.value === "" ? undefined : e.target.value === "__none" ? null : Number.isNaN(Number(e.target.value)) ? e.target.value : Number(e.target.value) })} />}
      {f.type === "formats" && <Chips options={FORMATS} value={c.value} onChange={(value) => set({ value })} testid={tid} />}
      {f.type === "list" && <Chips options={f.options(lookups)} value={c.value} onChange={(value) => set({ value })} testid={tid} />}
      {f.type === "list" && c.mode === "replace" && <p className="text-[11px] text-amber-300/90">Removed from every other {f.label.toLowerCase().replace(/s$/, "")}{c.value.length ? "" : " (none picked: removed from all)"}.</p>}
      {f.type === "expiry" && <ExpiryEditor c={c} set={set} lookups={lookups} tid={tid} />}
      {f.type === "restart" && <AutoRestartField value={c.value} onChange={(value) => set({ value })} testid={tid} />}
      {f.type === "audio" && <AudioRule c={c} set={set} tid={tid} />}
      {f.type === "subs" && c.mode === "rule" && <Input value={c.value} onChange={(e) => set({ value: e.target.value })} placeholder="Languages: fra, eng" data-testid={`${tid}-langs`} />}
      {f.type === "tree" && <TreeEditor c={c} set={set} lookups={lookups} tid={tid} />}
      {f.type === "overlay" && c.mode === "copy" && <LookupSelect className="w-72" endpoint="/admin/streams" query={{ stream_type: "live" }} placeholder="Pick the channel to copy from" value={c.value || ""} onChange={(x) => set({ value: x ? Number(x) : undefined })} testid={tid} />}
      {f.type === "overlay" && c.mode === "off" && <p className="text-[11px] text-slate-400">The channels play their source as it is (no transcode).</p>}
      {f.type === "series" && <LookupSelect className="w-72" endpoint="/admin/series" placeholder="Pick the series" value={c.value || ""} onChange={(x) => set({ value: x ? Number(x) : undefined })} testid={tid} />}
    </div>
  );
}

function ChangeCard({ kind, c, set, remove, lookups }) {
  const f = fieldOf(kind, c.key);
  const miss = missing(c, f);
  return (
    <div className={cx("rounded-md border p-3 space-y-2 rise", miss ? "border-amber-500/40 bg-amber-500/[0.04]" : "border-white/10 bg-side/60")} data-testid={`mass-change-${c.key}`}>
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0"><div className="text-[10px] uppercase tracking-wider text-slate-500">{f.group}</div><div className="text-xs font-semibold text-slate-100">{f.label}</div>
          {f.hint && <div className="text-[11px] text-slate-500">{f.hint}</div>}</div>
        <button type="button" onClick={remove} title="Remove this change" className="text-slate-500 hover:text-rose-300 transition-colors" data-testid={`mass-remove-${c.key}`}><Trash2 className="w-3.5 h-3.5" /></button>
      </div>
      <ChangeEditor kind={kind} c={c} set={set} lookups={lookups} />
      {miss && <p className="text-[11px] text-amber-300" data-testid={`mass-missing-${c.key}`}>{miss}</p>}
    </div>
  );
}

function AddChange({ kind, changes, add }) {
  const K = KINDS[kind];
  const [open, setOpen] = useState(false);
  const [q, setQ] = useState("");
  const taken = changes.map((c) => c.key);
  const renew = renewing(changes);
  const list = K.fields.filter((f) => !taken.includes(f.key) && (!q || `${f.label} ${f.group} ${f.hint || ""}`.toLowerCase().includes(q.toLowerCase())));
  if (!open) return <Button icon={Plus} onClick={() => setOpen(true)} className="w-full h-9 border-dashed" data-testid="mass-add-change-btn">Add a change</Button>;
  return (
    <div className="rounded-md border border-blue-500/30 bg-side p-2 space-y-2 rise" data-testid="mass-add-change-panel" onKeyDown={(e) => e.key === "Escape" && setOpen(false)}>
      <div className="flex items-center gap-2">
        <div className="relative flex-1"><Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
          <Input autoFocus className="pl-8" placeholder="What do you want to change?" value={q} onChange={(e) => setQ(e.target.value)} data-testid="mass-add-change-search" /></div>
        <button type="button" onClick={() => { setOpen(false); setQ(""); }} className="text-slate-500 hover:text-slate-200" data-testid="mass-add-change-close"><X className="w-4 h-4" /></button>
      </div>
      <div className="max-h-72 overflow-y-auto space-y-2 pr-1">
        {K.groups.map((g) => { const items = list.filter((f) => f.group === g); return items.length > 0 && (
          <div key={g}>
            <div className="px-1 text-[10px] uppercase tracking-wider text-slate-500 mb-1">{g}</div>
            {items.map((f) => { const off = renew && RENEW_SETS.includes(f.key); return (
              <button type="button" key={f.key} disabled={off} onClick={() => { add(f); setOpen(false); setQ(""); }} data-testid={`mass-add-${f.key}`}
                className="w-full text-left px-2 py-1.5 rounded hover:bg-white/5 disabled:opacity-40 disabled:hover:bg-transparent transition-colors">
                <div className="text-xs text-slate-200">{f.label}</div>
                <div className="text-[10px] text-slate-500">{off ? "Set by the package renewal" : f.hint || "\u00a0"}</div>
              </button>); })}
          </div>); })}
        {!list.length && <p className="text-[11px] text-slate-500 px-1 py-2">Nothing matches.</p>}
      </div>
    </div>
  );
}

function useItems(kind) {
  const [q, setQ] = useState("");
  const [filter, setFilter] = useState({});
  const [page, setPage] = useState(1);
  const [per, setPer] = useState(50);
  const [sel, setSel] = useState([]);
  const [all, setAll] = useState(false);
  const [data, setData] = useState({ total: 0, rows: [] });
  const [loading, setLoading] = useState(false);
  const [sort, setSort] = useState(null);
  const load = useCallback(() => {
    setLoading(true);
    // every episode of every series, the newest first; a series picked: its seasons in order
    const order = sort ? { sort: sort.key, dir: sort.dir } : kind === "episodes" && !filter.series_id ? { sort: "id", dir: "desc" } : {};
    api(`/admin/${kind}`, { query: { ...withLive(kind, filter), ...order, page, per_page: per } }).then(setData).catch(() => setData({ total: 0, rows: [] })).finally(() => setLoading(false));
  }, [kind, filter, page, per, sort]);
  useEffect(load, [load]);
  useEffect(() => {
    if ((filter.q || "") === q) return undefined;
    const t = setTimeout(() => { setFilter((f) => ({ ...f, q })); setPage(1); }, 350);
    return () => clearTimeout(t);
  }, [q]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => { setSel([]); }, [filter]);
  const setF = (k, v) => { setFilter((f) => ({ ...f, ...(typeof k === "object" ? k : { [k]: v }) })); setPage(1); };
  const count = all ? data.total : sel.length;
  const target = all ? { all: true, filter: withLive(kind, filter) } : { ids: sel };
  return { q, setQ, filter, setF, page, setPage, per, setPer, sel, setSel, all, setAll, data, loading, load, count, target, sort, setSort };
}

// header checkbox adds / removes this page only: the selection is kept across pages
const pageSel = (sel, rows, setSel) => (next) => {
  const ids = rows.map((r) => r.id);
  if (next.length === 0) return setSel(sel.filter((x) => !ids.includes(x)));
  if (next.length === ids.length && next.every((x, i) => x === ids[i])) return setSel([...new Set([...sel, ...ids])]);
  return setSel(next);
};

function StepItems({ kind, it, lookups }) {
  const K = KINDS[kind];
  const cols = K.cols.map((c) => (c.render ? { ...c, render: (r) => c.render(r, lookups) } : c));
  return (
    <Card className="overflow-hidden" data-testid={`mass-list-${kind}`}>
      <div className="p-4 space-y-3 border-b border-white/10">
        <StepHead n={1} title={`Choose the ${K.label.toLowerCase()}`} done={it.count > 0} sub="Tick them in the list, or take everything that matches the filters" />
        <Segmented value={it.all ? "all" : "pick"} onChange={(v) => it.setAll(v === "all")} testid="mass-scope"
          options={[["pick", `Ticked in the list (${it.sel.length})`], ["all", `Everything matching the filters (${it.data.total})`]]} />
        <div className="flex flex-wrap gap-2">
          <div className="relative w-56"><Search className="w-3.5 h-3.5 absolute left-2.5 top-2.5 text-slate-500" />
            <Input className="pl-8" placeholder="Search" value={it.q} onChange={(e) => it.setQ(e.target.value)} data-testid="mass-search" /></div>
          {K.series && <LookupSelect className="w-64" endpoint="/admin/series" placeholder="All series" value={it.filter.series_id || ""} onChange={(x) => it.setF({ series_id: x, season: "" })} testid="mass-filter-series" />}
          {K.series && it.filter.series_id && <Input type="number" min="0" className="w-28" placeholder="Any season" value={it.filter.season || ""} onChange={(e) => it.setF("season", e.target.value)} data-testid="mass-filter-season" />}
          {K.filters(lookups).map(([k, label, options]) => (
            <div key={k} className="w-44"><Select value={it.filter[k] || ""} placeholder={label} options={options} onChange={(e) => it.setF(k, e.target.value)} data-testid={`mass-filter-${k}`} /></div>
          ))}
        </div>
      </div>
      <div className="px-4 py-2 flex flex-wrap items-center gap-3 text-[11px] border-b border-white/5 bg-blue-500/[0.03]" data-testid="mass-selection-bar">
        <span className="font-mono text-slate-200" data-testid="mass-selected-count">{it.all ? `All ${it.data.total} matching items` : `${it.sel.length} ticked`}</span>
        {it.all && <span className="text-slate-500">including the ones on other pages</span>}
        {!it.all && it.sel.length > 0 && <span className="text-slate-500">kept when you change page</span>}
        {!it.all && it.sel.length > 0 && <button className="text-slate-400 hover:text-slate-200 inline-flex items-center gap-1" onClick={() => it.setSel([])} data-testid="mass-clear-selection"><X className="w-3 h-3" />Clear</button>}
      </div>
      <DataTable rows={it.data.rows} columns={cols} sel={it.all ? undefined : it.sel} setSel={it.all ? undefined : pageSel(it.sel, it.data.rows, it.setSel)} loading={it.loading} sort={it.sort} onSort={(k) => { it.setSort(nextSort(k)); it.setPage(1); }} testid="mass-table" />
      <Pager total={it.data.total} page={it.page} per={it.per} setPage={it.setPage} setPer={it.setPer} testid="mass-table" sizes={MASS_SIZES} />
    </Card>
  );
}

function StepChanges({ kind, changes, setChanges, lookups, toast }) {
  const add = (f) => setChanges([...changes, newChange(f)]);
  const update = (key, patch) => {
    let next = changes.map((c) => (c.key === key ? { ...c, ...patch } : c));
    if (key === "expiry" && patch.mode === "renew") {
      const gone = next.filter((c) => RENEW_SETS.includes(c.key));
      if (gone.length) { next = next.filter((c) => !RENEW_SETS.includes(c.key)); toast(`Removed ${gone.map((c) => fieldOf(kind, c.key).label).join(", ")}: the package sets them`); }
    }
    setChanges(next);
  };
  return (
    <Card className="p-4 space-y-3" data-testid={`mass-changes-${kind}`}>
      <StepHead n={2} title="Choose what to change" done={changes.length > 0} sub="Only these changes are written: everything else stays as it is" />
      {changes.length === 0 && <p className="text-[11px] text-slate-500 rounded-md border border-dashed border-white/10 px-3 py-4 text-center" data-testid="mass-no-change">No change yet. Click “Add a change”, for example {fieldOf(kind, KINDS[kind].fields[0].key).label.toLowerCase()}.</p>}
      {changes.map((c) => <ChangeCard key={c.key} kind={kind} c={c} lookups={lookups} set={(p) => update(c.key, p)} remove={() => setChanges(changes.filter((x) => x.key !== c.key))} />)}
      <AddChange kind={kind} changes={changes} add={add} />
    </Card>
  );
}

function Impact({ items }) {
  if (!items?.length) return null;
  return (
    <div className="space-y-1.5" data-testid="mass-impact">
      {items.map((x, i) => (
        <div key={i} className={cx("flex gap-2 rounded-md border px-3 py-2 text-[11px]", x.level === "warn" ? "border-amber-500/30 bg-amber-500/[0.07] text-amber-100" : "border-white/10 bg-side text-slate-300")} data-testid={`mass-impact-${i}`}>
          {x.level === "warn" ? <AlertTriangle className="w-3.5 h-3.5 shrink-0 text-amber-300 mt-px" /> : <Info className="w-3.5 h-3.5 shrink-0 text-slate-400 mt-px" />}<span>{x.text}</span>
        </div>
      ))}
    </div>
  );
}

function Sample({ kind, pv, lookups, changes }) {
  if (!pv?.sample?.length) return null;
  const tree = changes.some((c) => c.key === "tree");
  const diff = (s) => Object.keys(s.after).filter((k) => k !== "id" && (tree || k !== "server_tree") && JSON.stringify(s.before[k]) !== JSON.stringify(s.after[k]));
  return (
    <div className="rounded-md border border-white/10 overflow-hidden" data-testid="mass-sample">
      <div className="px-3 py-1.5 text-[10px] uppercase tracking-wider text-slate-500 bg-side/80 border-b border-white/10">Before → after{pv.count > pv.sample.length ? ` · first ${pv.sample.length} of ${pv.count}` : ""}</div>
      {pv.sample.map((s) => { const ks = diff(s); return (
        <div key={s.id} className="px-3 py-2 border-b border-white/5 last:border-0 text-[11px]" data-testid={`mass-sample-${s.id}`}>
          <div className="font-mono text-blue-300 truncate">{s.label || `#${s.id}`}</div>
          {ks.length === 0 && <div className="text-slate-500">{kind === "lines" ? "Already like this" : "No column change (bouquets are updated separately)"}</div>}
          {ks.map((k) => (
            <div key={k} className="grid grid-cols-[110px_1fr] gap-2"><span className="text-slate-500 truncate">{keyLabel(kind, k)}</span>
              <span className="min-w-0 truncate"><span className="text-slate-400 line-through decoration-slate-600">{show(k, s.before[k], lookups)}</span><span className="text-slate-500 mx-1.5">→</span><span className="text-emerald-300">{show(k, s.after[k], lookups)}</span></span></div>
          ))}
        </div>); })}
    </div>
  );
}

function StepCheck({ kind, it, changes, lookups, pv, pvBusy, apply, restart, setRestart }) {
  const K = KINDS[kind];
  const incomplete = changes.filter((c) => missing(c, fieldOf(kind, c.key))).length;
  const block = !it.count ? "Choose the items in step 1" : !changes.length ? "Add at least one change in step 2" : incomplete ? `Complete the highlighted change${incomplete > 1 ? "s" : ""} in step 2` : null;
  return (
    <Card className="p-4 space-y-3" data-testid={`mass-check-${kind}`}>
      <StepHead n={3} title="Check and apply" sub="You can undo a mass edit for 24 hours" />
      {block ? <p className="text-[11px] text-slate-500" data-testid="mass-check-blocked">{block}</p> : (
        <>
          <div className="text-xs text-slate-200" data-testid="mass-summary"><b className="font-mono">{changes.length}</b> change{changes.length > 1 ? "s" : ""} on <b className="font-mono">{it.count}</b> {it.count > 1 ? K.label.toLowerCase() : K.one}</div>
          <ul className="space-y-0.5 text-[11px] text-slate-400 list-disc pl-4" data-testid="mass-summary-list">{changes.map((c) => <li key={c.key}>{sentence(kind, c, lookups)}</li>)}</ul>
          {pvBusy && !pv && <p className="text-[11px] text-slate-500">Checking…</p>}
          {pv?.error && <p className="text-[11px] text-rose-300" data-testid="mass-preview-error">{pv.error}</p>}
          {pv && !pv.error && <><Impact items={pv.impact} /><Sample kind={kind} pv={pv} lookups={lookups} changes={changes} /></>}
        </>
      )}
      {kind === "streams" && (
        <div className="space-y-1" data-testid="mass-restart-on-edit-row">
          <Toggle checked={restart} onChange={setRestart} label="Restart on edit" testid="mass-restart-on-edit" />
          <p className="text-[11px] text-slate-500">{restart ? "The channels playing restart when you apply." : "The channels playing keep playing: the changes apply at their next restart."}</p>
        </div>
      )}
      <Button variant="primary" icon={ListChecks} className="w-full h-9" disabled={!!block || !pv || !!pv.error || pvBusy} onClick={apply} data-testid="mass-apply-btn">
        Apply to {it.count} {it.count === 1 ? K.one : K.label.toLowerCase()}
      </Button>
    </Card>
  );
}

function UndoBar({ kind, version, onDone, toast }) {
  const [u, setU] = useState(null);
  const [ask, setAsk] = useState(false);
  const [busy, setBusy] = useState(false);
  useEffect(() => { api(`/admin/mass/${kind}/undo`).then(setU).catch(() => setU(null)); }, [kind, version]);
  if (!u) return null;
  const go = async () => {
    setBusy(true);
    try { const r = await api(`/admin/mass/${kind}/undo/${u.id}`, { method: "POST" }); toast(`${r.restored} item(s) put back as they were`); setAsk(false); onDone(); } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  return (
    <div className="flex flex-wrap items-center gap-3 rounded-lg border border-white/10 bg-surface px-4 py-2.5 text-[11px]" data-testid="mass-undo-bar">
      <RotateCcw className="w-3.5 h-3.5 text-slate-400" />
      <span className="text-slate-300">Last mass edit: <b className="font-mono">{u.count}</b> item(s) · {(u.cols || []).map((k) => keyLabel(kind, k)).join(", ") || "bouquets"} · by {u.actor_name || "admin"}, {ago(u.created_at)}</span>
      <Button className="ml-auto h-7" icon={RotateCcw} onClick={() => setAsk(true)} data-testid="mass-undo-btn">Undo</Button>
      <Confirm open={ask} danger={false} busy={busy} title="Undo the last mass edit" onCancel={() => setAsk(false)} onConfirm={go}
        message={`The ${u.count} item(s) get back the values they had before. Items edited since then also get these older values back.`} />
    </div>
  );
}

function KindEditor({ kind, lookups }) {
  const toast = useToast();
  const K = KINDS[kind];
  const it = useItems(kind);
  const [changes, setChanges] = useState([]);
  const [pv, setPv] = useState(null);
  const [pvBusy, setPvBusy] = useState(false);
  const [confirm, setConfirm] = useState(false);
  const [busy, setBusy] = useState(false);
  const [version, setVersion] = useState(0);
  const [restart, setRestart] = useState(false);
  const seq = useRef(0);
  const ready = changes.length > 0 && changes.every((c) => !missing(c, fieldOf(kind, c.key)));
  const body = useMemo(() => (ready ? { ...buildBody(kind, changes), ...(kind === "streams" ? { restart_on_edit: restart } : {}) } : null), [kind, changes, ready, restart]);
  const key = JSON.stringify([body, it.target, version]);
  useEffect(() => {
    setPv(null);
    if (!body || !it.count) return undefined;
    const n = ++seq.current;
    const t = setTimeout(() => {
      setPvBusy(true);
      api(`/admin/mass/${kind}`, { method: "POST", body: { ...body, ...it.target, preview: true } })
        .then((r) => n === seq.current && setPv(r)).catch((e) => n === seq.current && setPv({ error: e.message })).finally(() => n === seq.current && setPvBusy(false));
    }, 450);
    return () => clearTimeout(t);
  }, [key]); // eslint-disable-line react-hooks/exhaustive-deps
  const apply = async () => {
    setBusy(true);
    try {
      const r = await api(`/admin/mass/${kind}`, { method: "POST", body: { ...body, ...it.target } });
      toast(`${r.updated} ${r.updated === 1 ? K.one : K.label.toLowerCase()} updated${r.bouquets_changed ? ` · ${r.bouquets_changed} bouquet(s) changed` : ""}`);
      setConfirm(false); setChanges([]); setRestart(false); it.setSel([]); it.setAll(false); it.load(); setVersion((v) => v + 1);
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const warns = (pv?.impact || []).filter((x) => x.level === "warn");
  return (
    <div className="space-y-4">
      <UndoBar kind={kind} version={version} toast={toast} onDone={() => { it.load(); setVersion((v) => v + 1); }} />
      <div className="grid xl:grid-cols-[minmax(0,1.1fr)_minmax(0,1fr)] gap-4 items-start">
        <StepItems kind={kind} it={it} lookups={lookups} />
        <div className="space-y-4">
          <StepChanges kind={kind} changes={changes} setChanges={setChanges} lookups={lookups} toast={toast} />
          <StepCheck kind={kind} it={it} changes={changes} lookups={lookups} pv={pv} pvBusy={pvBusy} apply={() => setConfirm(true)} restart={restart} setRestart={setRestart} />
        </div>
      </div>
      <Confirm open={confirm} danger={warns.length > 0} busy={busy} title={`Apply to ${it.count} ${it.count === 1 ? K.one : K.label.toLowerCase()}`} onCancel={() => setConfirm(false)} onConfirm={apply}
        message={`${changes.map((c) => sentence(kind, c, lookups)).join(" · ")}.${warns.length ? ` ${warns.map((w) => w.text).join(". ")}.` : ""} You can undo it from this page for 24 hours.`} />
    </div>
  );
}

export default function MassEdit() {
  const { user } = useAuth();
  const [lookups] = useLookups();
  const kinds = useMemo(() => Object.keys(KINDS).filter((k) => can(user, KINDS[k].page)), [user]);
  const [kind, setKind] = useUrlTab("kind", kinds, kinds[0]);
  return (
    <div className="space-y-4 rise" data-testid="mass-edit-page">
      <PageHead title="Mass Edit" sub="Change many items at once: 1. choose them, 2. choose the changes, 3. check and apply." />
      {kinds.length === 0 ? <Card className="p-6 text-xs text-slate-400" data-testid="mass-no-access">Your group cannot edit content or lines.</Card> : <>
        <Card className="p-2 flex flex-wrap items-center gap-3"><span className="px-2 text-[11px] uppercase tracking-wider text-slate-500">What do you want to edit?</span>
          <Tabs testid="mass-tab" value={kind} onChange={setKind} tabs={kinds.map((k) => [k, KINDS[k].label, KINDS[k].icon])} /></Card>
        <KindEditor key={kind} kind={kind} lookups={lookups} />
      </>}
    </div>
  );
}
