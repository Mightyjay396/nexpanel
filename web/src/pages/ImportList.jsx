import { useMemo, useRef, useState } from "react";
import { FileUp, ListPlus } from "lucide-react";
import { api } from "../api";
import { DataTable, useLookups, useRowSort } from "../Resource";
import { Pager } from "../Filters";
import { Button, Card, Input, PageHead, Select, Tabs, Textarea, Toggle, cx, useToast } from "../ui";
import { ServerChips } from "./VodPickers";

// Content > Import list: an M3U / M3U8 list (URL, pasted or a file); choose what to add (live channels, movies,
// series) and whether its groups become categories (an existing category of the same name is reused)
const KINDS = [["live", "Live channels"], ["movie", "Movies"], ["episode", "Series"]];
const CAT_KEY = { live: "live_category", movie: "movie_category", episode: "series_category" };
const CAT_KIND = { live: "live", movie: "movie", episode: "series" };

function Source({ busy, read }) {
  const [src, setSrc] = useState("url");
  const [url, setUrl] = useState("");
  const [text, setText] = useState("");
  const [file, setFile] = useState(null);
  const ref = useRef(null);
  const ready = src === "url" ? url.trim() : src === "text" ? text.trim() : file;
  const go = () => read(src === "url" ? { url: url.trim(), slim: true } : { raw: src === "text" ? text : file });
  return (
    <Card className="p-5 space-y-3" data-testid="import-list-source">
      <Tabs testid="import-list-src" value={src} onChange={setSrc} tabs={[["url", "From a URL"], ["text", "Paste the list"], ["file", "From a file"]]} />
      {src === "url" && <Input value={url} onChange={(e) => setUrl(e.target.value)} placeholder="http://provider.example/get.php?username=…&type=m3u_plus" data-testid="import-list-url-input" />}
      {src === "text" && <Textarea rows={10} value={text} onChange={(e) => setText(e.target.value)} placeholder="#EXTM3U&#10;#EXTINF:-1 tvg-id=&quot;…&quot; tvg-logo=&quot;…&quot; group-title=&quot;News&quot;,Channel&#10;http://…/live/…/1.ts" data-testid="import-list-text-input" />}
      {src === "file" && <div className="flex items-center gap-3">
        <input ref={ref} type="file" accept=".m3u,.m3u8,.txt,audio/x-mpegurl,application/vnd.apple.mpegurl" className="hidden" onChange={(e) => setFile(e.target.files?.[0] || null)} data-testid="import-list-file-input" />
        <Button icon={FileUp} onClick={() => ref.current?.click()} data-testid="import-list-file-btn">Choose the .m3u / .m3u8 file</Button>
        <span className="text-xs text-slate-400 font-mono" data-testid="import-list-file-name">{file ? `${file.name} · ${Math.ceil(file.size / 1024)} KB` : "No file chosen"}</span>
      </div>}
      <p className="text-[11px] text-slate-500">Live channels, movies and episodes (names with S01E02) are found in the list. Nothing is added before you choose.</p>
      <Button variant="primary" loading={busy} disabled={!ready} onClick={go} data-testid="import-list-read-btn">Read the list</Button>
      {busy && <p className="text-[11px] text-slate-400" data-testid="import-list-reading">Sending and reading the list… a list of 100 MB takes a minute or two.</p>}
    </Card>
  );
}

function Kinds({ pv, kinds, setKinds }) {
  const n = { live: pv.live, movie: pv.movies, episode: pv.episodes };
  const label = (k) => (k === "episode" ? `${pv.series} series · ${pv.episodes} episode(s)` : `${n[k]}`);
  return (
    <div className="space-y-1.5" data-testid="import-list-kinds">
      <div className="text-[11px] uppercase tracking-wider text-slate-400">What to add</div>
      <div className="flex flex-wrap gap-2">
        {KINDS.filter(([k]) => pv.kinds.includes(k)).map(([k, l]) => { const on = kinds.includes(k); return (
          <button type="button" key={k} disabled={!n[k]} onClick={() => setKinds(on ? kinds.filter((x) => x !== k) : [...kinds, k])} data-testid={`import-list-kind-${k}`} data-on={on ? "1" : "0"}
            className={cx("px-3 py-1.5 rounded-md border text-xs transition-colors disabled:opacity-40", on ? "bg-blue-600/25 border-blue-500/60 text-blue-100" : "border-white/10 text-slate-400 hover:border-white/25")}>
            {l} <span className="font-mono text-slate-400">({label(k)})</span>
          </button>); })}
      </div>
    </div>
  );
}

function Categories({ pv, kinds, o, set, lookups }) {
  return (
    <div className="space-y-2" data-testid="import-list-categories">
      <Toggle checked={o.auto_categories} onChange={(v) => set({ auto_categories: v })} label="Create the categories automatically from the list's groups" testid="import-list-auto-cat-toggle" />
      <p className="text-[11px] text-slate-500 -mt-1">{o.auto_categories
        ? `One category per group (${kinds.map((k) => pv.groups[CAT_KIND[k]] || 0).reduce((a, b) => a + b, 0)} group(s)); a category that already exists with the same name and type is reused.`
        : "Choose the category of each type (or none)."}</p>
      {!o.auto_categories && <div className="grid sm:grid-cols-3 gap-3">{kinds.map((k) => (
        <div key={k} className="space-y-1"><div className="text-[11px] text-slate-400">{KINDS.find((x) => x[0] === k)[1]} go in</div>
          <Select value={String(o[CAT_KEY[k]] ?? "none")} onChange={(e) => set({ [CAT_KEY[k]]: e.target.value === "none" ? "none" : Number(e.target.value) })} data-testid={`import-list-cat-${k}`}
            options={[{ value: "none", label: "No category" }, ...(lookups.categories || []).filter((c) => c.kind === CAT_KIND[k]).map((c) => ({ value: c.id, label: c.name }))]} />
        </div>))}</div>}
    </div>
  );
}

function Options({ kinds, o, set, lookups }) {
  const vod = kinds.includes("movie") || kinds.includes("episode");
  return (
    <div className="space-y-3" data-testid="import-list-options">
      {kinds.includes("live") && <div className="space-y-1"><div className="text-[11px] text-slate-400">Live channels start</div>
        <Select className="max-w-sm" value={o.always_on ? "on" : "demand"} onChange={(e) => set({ always_on: e.target.value === "on" })} data-testid="import-list-start"
          options={[{ value: "demand", label: "On demand (when a viewer watches)" }, { value: "on", label: "Always on (24/7)" }]} /></div>}
      <div className="space-y-1"><div className="text-[11px] text-slate-400">Delivered by (none ticked: the main server)</div>
        <ServerChips servers={lookups.servers} value={o.server_ids} onChange={(x) => set({ server_ids: x })} testid="import-list-servers" /></div>
      <div className="space-y-1"><div className="text-[11px] text-slate-400">Also add them to these bouquets</div>
        <div className="flex flex-wrap gap-1.5">{(lookups.bouquets || []).map((b) => { const on = o.bouquet_ids.includes(b.id); return (
          <button type="button" key={b.id} onClick={() => set({ bouquet_ids: on ? o.bouquet_ids.filter((x) => x !== b.id) : [...o.bouquet_ids, b.id] })} data-testid={`import-list-bouquet-${b.id}`}
            className={cx("px-2 py-0.5 rounded text-[11px] border", on ? "bg-blue-600/25 border-blue-500/50 text-blue-200" : "border-white/10 text-slate-400")}>{b.name}</button>); })}</div></div>
      {vod && <Toggle checked={o.tmdb} onChange={(v) => set({ tmdb: v })} label="Add the TMDB info to movies and series (poster, plot, cast...)" testid="import-list-tmdb-toggle" />}
    </div>
  );
}

const COLS = [
  { key: "kind", label: "Type", render: (r) => <span className={{ live: "text-emerald-300", movie: "text-sky-300", episode: "text-violet-300" }[r.kind]}>{{ live: "Live", movie: "Movie", episode: "Episode" }[r.kind]}</span> },
  { key: "name", label: "Name", sortValue: (r) => (r.kind === "movie" || r.kind === "live" ? r.name : `${r.series} ${String(r.season).padStart(3, "0")}${String(r.episode).padStart(4, "0")}`), render: (r) => (r.kind === "episode" ? `${r.series} · S${String(r.season).padStart(2, "0")}E${String(r.episode).padStart(2, "0")}` : `${r.name}${r.year ? ` (${r.year})` : ""}`) },
  { key: "group", label: "Group" },
  { key: "exists", label: "", render: (r) => (r.exists ? <span className="text-amber-300 text-[11px]">already here</span> : "") },
];

function Result({ r, again }) {
  return (
    <Card className="p-5 space-y-2 text-sm" data-testid="import-list-result">
      {r.error
        ? <p className="text-rose-300 font-semibold" data-testid="import-list-result-error">Import stopped: {r.error} ({r.left} item(s) not imported)</p>
        : <p className="text-emerald-300 font-semibold">Import done</p>}
      <p data-testid="import-list-result-live">{r.live_added || 0} live channel(s) added{r.live_skipped ? `, ${r.live_skipped} already there` : ""}</p>
      <p data-testid="import-list-result-vod">{r.movies_added || 0} movie(s) added{r.movies_skipped ? `, ${r.movies_skipped} already there` : ""} · {r.episodes_added || 0} episode(s) in {r.series_touched || 0} series ({r.series_created || 0} new)</p>
      <p data-testid="import-list-result-cats">{r.categories_created || 0} categor{r.categories_created === 1 ? "y" : "ies"} created</p>
      {r.tmdb_queued > 0 && <p className="text-slate-400 text-xs">TMDB info is being added in the background ({r.tmdb_queued} title(s)).</p>}
      <Button onClick={again} data-testid="import-list-again-btn">Import another list</Button>
    </Card>
  );
}

// the ticked items are imported by parts (their numbers: the list stays on the panel); a series is never cut in two parts
const PART = 5000;
function parts(items) {
  const out = []; let cur = [];
  for (const x of items) {
    const p = cur[cur.length - 1];
    const same = p && p.kind === "episode" && x.kind === "episode" && p.series.toLowerCase() === x.series.toLowerCase();
    if (cur.length >= PART && !same) { out.push(cur); cur = []; }
    cur.push(x);
  }
  if (cur.length) out.push(cur);
  return out;
}

export default function ImportList() {
  const toast = useToast();
  const [lookups] = useLookups();
  const [pv, setPv] = useState(null);
  const [kinds, setKinds] = useState([]);
  const [sel, setSel] = useState(() => new Set());
  const [prog, setProg] = useState(null);
  const [tab, setTab] = useState("all");
  const [page, setPage] = useState(1);
  const [per, setPer] = useState(100);
  const [o, setO] = useState({ auto_categories: true, always_on: false, server_ids: [], bouquet_ids: [], tmdb: true });
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState(null);
  const set = (x) => setO({ ...o, ...x });
  const read = async (src) => {
    setBusy(true);
    try {
      const r = await api("/admin/list_import/preview", src.url ? { method: "POST", body: src } : { method: "POST", query: { raw: 1 }, raw: src.raw });
      const items = r.items.map((x) => ({ ...x, id: x.n }));
      setPv({ ...r, items }); setSel(new Set(items.filter((x) => !x.exists).map((x) => x.id)));
      setKinds(r.kinds.filter((k) => items.some((x) => x.kind === k))); setTab("all"); setPage(1); setDone(null);
      set({ server_ids: (lookups.servers || []).filter((s) => s.role === "lb").map((s) => s.id) });
    } catch (e) { toast(e.message, "err"); }
    setBusy(false);
  };
  const shown = useMemo(() => (pv?.items || []).filter((x) => kinds.includes(x.kind) && (tab === "all" || x.kind === tab)), [pv, kinds, tab]);
  const [sorted, sortP] = useRowSort(shown, COLS);
  const chosen = useMemo(() => (pv?.items || []).filter((x) => kinds.includes(x.kind) && sel.has(x.id)), [pv, kinds, sel]);
  const run = async () => {
    setBusy(true);
    const ps = parts(chosen), sum = {};
    let i = 0, sent = 0;
    try {
      for (; i < ps.length; i++) {
        setProg([sent, chosen.length]);
        const r = await api("/admin/list_import/import", { method: "POST", body: { ...o, token: pv.token, ns: ps[i].map((x) => x.n), done: i === ps.length - 1 } });
        for (const [k, v] of Object.entries(r)) if (typeof v === "number") sum[k] = (sum[k] || 0) + v;
        sent += ps[i].length;
      }
      setDone(sum);
    } catch (e) {
      if (i > 0) setDone({ ...sum, error: e.message, left: chosen.length - sent }); else toast(e.message, "err");
    }
    setProg(null); setBusy(false);
  };
  const ids = sorted.slice((page - 1) * per, page * per).map((x) => x.id);
  const tickPage = (next) => { const s = new Set(sel), on = new Set(next); ids.forEach((id) => (on.has(id) ? s.add(id) : s.delete(id))); setSel(s); };
  const untickShown = () => { const s = new Set(sel); shown.forEach((x) => s.delete(x.id)); setSel(s); };
  return (
    <div className="space-y-6" data-testid="import-list-page">
      <PageHead title="Import list" sub="Add the live channels, movies and series of an M3U / M3U8 list" />
      {!pv && <Source busy={busy} read={read} />}
      {pv && done && <Result r={done} again={() => { setPv(null); setDone(null); }} />}
      {pv && !done && <Card className="p-5 space-y-5" data-testid="import-list-preview">
        <p className="text-xs text-slate-300" data-testid="import-list-summary">{pv.live} live channel(s), {pv.movies} movie(s), {pv.episodes} episode(s) in {pv.series} series
          {pv.existing ? ` · ${pv.existing} already here (not ticked)` : ""}{pv.not_allowed ? ` · ${pv.not_allowed} of a type you cannot add` : ""}</p>
        <Kinds pv={pv} kinds={kinds} setKinds={(k) => { setKinds(k); setPage(1); setTab("all"); }} />
        {kinds.length > 0 && <>
          <Categories pv={pv} kinds={kinds} o={o} set={set} lookups={lookups} />
          <Options kinds={kinds} o={o} set={set} lookups={lookups} />
          <div className="flex flex-wrap items-center gap-2">
            <Tabs testid="import-list-tab" value={tab} onChange={(t) => { setTab(t); setPage(1); }} tabs={[["all", "All"], ...KINDS.filter(([k]) => kinds.includes(k))]} />
            <Button className="h-7" onClick={() => setSel(new Set([...sel, ...shown.map((x) => x.id)]))} data-testid="import-list-select-all">Tick all shown</Button>
            <Button className="h-7" onClick={untickShown} data-testid="import-list-select-none">Untick all shown</Button>
            <span className="text-[11px] text-slate-400 font-mono" data-testid="import-list-selected">{chosen.length} ticked</span>
          </div>
          <DataTable {...sortP} rows={sorted.slice((page - 1) * per, page * per)} columns={COLS} sel={ids.filter((id) => sel.has(id))} setSel={tickPage} testid="import-list-table" />
          <Pager total={shown.length} page={page} per={per} setPage={setPage} setPer={setPer} testid="import-list-table" sizes={[100, 500, 1000]} />
        </>}
        <div className="flex gap-2">
          <Button onClick={() => setPv(null)} data-testid="import-list-back-btn">Another list</Button>
          <Button variant="primary" icon={ListPlus} loading={busy} disabled={!chosen.length} onClick={run} data-testid="import-list-run-btn">Import {chosen.length} item(s)</Button>
        </div>
        {prog && <div className="space-y-1" data-testid="import-list-progress">
          <div className="h-1.5 rounded bg-white/10 overflow-hidden"><div className="h-full bg-blue-500 transition-[width] duration-300" style={{ width: `${Math.round((100 * prog[0]) / Math.max(1, prog[1]))}%` }} /></div>
          <p className="text-[11px] text-slate-400 font-mono" data-testid="import-list-progress-text">{prog[0]} / {prog[1]} imported…</p>
        </div>}
      </Card>}
    </div>
  );
}
